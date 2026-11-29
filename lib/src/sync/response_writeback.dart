import 'package:sqflite/sqflite.dart';

import '../models/outbox_row.dart';
import 'push_error.dart';

/// Applies a successful Frappe push response to local state. Spec §5.2.
///
/// In a single transaction:
/// 1. Updates the parent row's `server_name`, `modified`, sets
///    `sync_status='synced'`, clears error fields.
/// 2. For each child table, matches existing local rows by
///    `(parent_uuid, parentfield, idx)` and writes back the server's
///    `name` + `modified` for that idx slot.
/// 3. Flips the originating outbox row to `done`, stamping its
///    `server_name` and `last_attempt_at`.
class ResponseWriteback {
  /// Apply in a fresh `db.transaction(...)`. Use this when no surrounding
  /// transaction is active (tests, single-shot callers). PushEngine routes
  /// through [WriteQueue] in production, which calls [applyInTxn] directly.
  static Future<void> apply({
    required Database db,
    required OutboxRow row,
    required String parentTable,
    required Map<String, String> childTablesByFieldname,
    required Map<String, dynamic> response,
  }) async {
    await db.transaction((txn) async {
      await applyInTxn(
        txn: txn,
        row: row,
        parentTable: parentTable,
        childTablesByFieldname: childTablesByFieldname,
        response: response,
      );
    });
  }

  /// Apply using a caller-supplied transaction. PushEngine's WriteQueue
  /// path uses this so we don't nest `db.transaction(...)` (sqflite would
  /// deadlock).
  static Future<void> applyInTxn({
    required Transaction txn,
    required OutboxRow row,
    required String parentTable,
    required Map<String, String> childTablesByFieldname,
    required Map<String, dynamic> response,
  }) async {
    // DELETE: server sends no body. Hard-delete the local mirror and outbox
    // row — the tombstone is no longer needed once the server confirms.
    if (row.operation == OutboxOperation.delete) {
      await txn.delete(
        parentTable,
        where: 'mobile_uuid = ?',
        whereArgs: [row.mobileUuid],
      );
      for (final tableName in childTablesByFieldname.values) {
        await txn.delete(
          tableName,
          where: 'parent_uuid = ?',
          whereArgs: [row.mobileUuid],
        );
      }
      await txn.delete('outbox', where: 'id = ?', whereArgs: [row.id]);
      return;
    }

    // Frappe usually returns the server-assigned id as `name`. Some
    // endpoints (custom controllers, file upload, older versions) return
    // it as `docname` instead — accept either. If neither is present the
    // response is malformed; raise a structured error so the outbox row
    // is marked failed cleanly instead of crashing the WriteQueue task.
    final serverName = (response['name'] ?? response['docname']) as String?;
    if (serverName == null || serverName.isEmpty) {
      throw ServerRejection(
        status: 0,
        rawBody: 'Push response missing both "name" and "docname"',
      );
    }
    final serverModified = response['modified'] as String?;

    await _foldPulledCopy(
      txn: txn,
      row: row,
      parentTable: parentTable,
      childTables: childTablesByFieldname.values,
      serverName: serverName,
    );

    // Are any other non-done outbox rows pending for this uuid? If so,
    // leave sync_status='dirty' so the next push picks them up — flipping
    // to 'synced' would falsely advertise the doc is in sync with the
    // server while local edits remain queued. Spec §"In-flight collision
    // handling".
    final more = await txn.rawQuery(
      '''
      SELECT 1 FROM outbox
       WHERE doctype = ?
         AND mobile_uuid = ?
         AND id != ?
         AND state IN (?, ?, ?, ?, ?)
       LIMIT 1
      ''',
      [
        row.doctype,
        row.mobileUuid,
        row.id,
        OutboxState.pending.wireName,
        OutboxState.inFlight.wireName,
        OutboxState.failed.wireName,
        OutboxState.blocked.wireName,
        OutboxState.conflict.wireName,
      ],
    );
    final hasMore = more.isNotEmpty;

    await txn.update(
      parentTable,
      <String, Object?>{
        'server_name': serverName,
        'modified': serverModified,
        'sync_status': hasMore ? 'dirty' : 'synced',
        if (!hasMore) 'sync_error': null,
        if (!hasMore) 'error_code': null,
        if (!hasMore) 'push_base_payload': null,
        'sync_attempts': 0,
      },
      where: 'mobile_uuid = ?',
      whereArgs: [row.mobileUuid],
    );

    for (final entry in childTablesByFieldname.entries) {
      final fieldname = entry.key;
      final tableName = entry.value;
      final childList = response[fieldname] as List?;
      if (childList == null) continue;
      // Match priority:
      //   1. mobile_uuid — when mobile_control echoes it back, the
      //      most stable key.
      //   2. Position in the response list (0-based) against the
      //      local row's idx. Frappe's `base_document.append`
      //      overwrites idx=0 → 1 because `getattr(d, "idx", False)`
      //      treats 0 as falsy, so matching on `cm['idx']` directly
      //      silently misses the local row.
      for (var pos = 0; pos < childList.length; pos++) {
        final cm = Map<String, dynamic>.from(childList[pos] as Map);
        final values = <String, Object?>{
          'server_name': cm['name'],
          'modified': cm['modified'],
        };
        var updated = 0;
        final childMobileUuid = cm['mobile_uuid']?.toString();
        if (childMobileUuid != null && childMobileUuid.isNotEmpty) {
          updated = await txn.update(
            tableName,
            values,
            where: 'mobile_uuid = ?',
            whereArgs: [childMobileUuid],
          );
        }
        if (updated == 0) {
          await txn.update(
            tableName,
            values,
            where: 'parent_uuid = ? AND parentfield = ? AND idx = ?',
            whereArgs: [row.mobileUuid, fieldname, pos],
          );
        }
      }
    }

    // Outbox holds only owed-to-server work (Invariant 2). Delete the
    // row outright instead of marking it `done`.
    await txn.delete('outbox', where: 'id = ?', whereArgs: [row.id]);
  }

  /// Makes room for this record to take [serverName].
  ///
  /// Another local row may already hold it: a pull on an older SDK gave the
  /// phone's own ghost commit (an INSERT that timed out but committed) a fresh
  /// v4 row. Writing [serverName] onto this record would then break the
  /// unique `server_name` index and fail the push as UNKNOWN on every drain
  /// (SPEC-0030 v1.1 H1). That other row is a pulled copy of this same server
  /// record, so when it is clean (synced, nothing queued) it is deleted, with
  /// its child rows, and this record — the one the surveyor made, which local
  /// links point at — keeps the server row. A copy with unsent edits of its
  /// own is never deleted: [LocalServerNameClash] sends this push to
  /// `conflict` instead.
  static Future<void> _foldPulledCopy({
    required Transaction txn,
    required OutboxRow row,
    required String parentTable,
    required Iterable<String> childTables,
    required String serverName,
  }) async {
    final holders = await txn.query(
      parentTable,
      columns: ['mobile_uuid', 'sync_status'],
      where: 'server_name = ? AND mobile_uuid != ?',
      whereArgs: [serverName, row.mobileUuid],
      limit: 1,
    );
    if (holders.isEmpty) return;
    final otherUuid = holders.first['mobile_uuid'] as String;
    final queued = await txn.query(
      'outbox',
      columns: ['id'],
      where: 'doctype = ? AND mobile_uuid = ?',
      whereArgs: [row.doctype, otherUuid],
      limit: 1,
    );
    if (holders.first['sync_status'] != 'synced' || queued.isNotEmpty) {
      throw LocalServerNameClash(
        serverName: serverName,
        otherMobileUuid: otherUuid,
      );
    }
    await txn.delete(
      parentTable,
      where: 'mobile_uuid = ?',
      whereArgs: [otherUuid],
    );
    for (final childTable in childTables) {
      await txn.delete(
        childTable,
        where: 'parent_uuid = ?',
        whereArgs: [otherUuid],
      );
    }
  }
}
