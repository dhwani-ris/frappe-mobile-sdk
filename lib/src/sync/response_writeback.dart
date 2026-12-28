import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import '../database/daos/pending_attachment_dao.dart';
import '../database/schema/system_columns.dart';
import '../models/doc_type_meta.dart';
import '../models/outbox_row.dart';
import 'payload_serializer.dart';
import 'push_error.dart';

/// `docs__<doctype>.sync_op` of a document the server has accepted while its
/// attachments are still on the device. The queued UPDATE row then carries only
/// the attachments. Any later save overwrites it with INSERT/UPDATE, so an edit
/// is always sent in full.
const String kSyncOpAttachments = 'ATTACHMENTS';

/// Key in `docs__<doctype>.push_base_payload` for the ids of the attachments
/// the server has on the document. Only while [kSyncOpAttachments] applies.
const String kSentAttachmentsKey = '__sent_attachments';

/// Applies a successful Frappe push response to local state. Spec §5.2.
///
/// In a single transaction:
/// 1. Updates the parent row's `server_name`, `modified`, the server-owned
///    audit fields the response carried ([serverAuditColumnNames]), sets
///    `sync_status='synced'`, clears error fields.
/// 2. For each child table, matches existing local rows by
///    `(parent_uuid, parentfield, idx)` and writes back the server's
///    `name` + `modified` for that idx slot.
/// 3. Flips the originating outbox row to `done`, stamping its
///    `server_name` and `last_attempt_at`.
///
/// When the document was sent before its attachments
/// (`attachmentsDeferredFor`), step 3 re-queues the row as an UPDATE that
/// carries only the attachments, and the document stays `dirty`. That happens
/// in the same transaction, so a crash cannot leave a document marked synced
/// with a file still on the device. When one of them could not upload
/// (`stuckAttachment`), the row is blocked on it instead.
class ResponseWriteback {
  /// Apply in a fresh `db.transaction(...)`. Use this when no surrounding
  /// transaction is active (tests, single-shot callers). PushEngine routes
  /// through [WriteQueue] in production, which calls [applyInTxn] directly.
  ///
  /// Returns true when the row was re-queued to carry its attachments in the
  /// next pass.
  static Future<bool> apply({
    required Database db,
    required OutboxRow row,
    required String parentTable,
    required Map<String, String> childTablesByFieldname,
    required Map<String, dynamic> response,
    Map<String, Object?>? sent,
    DocTypeMeta? attachmentsDeferredFor,
    String? stuckAttachment,
  }) => db.transaction(
    (txn) => applyInTxn(
      txn: txn,
      row: row,
      parentTable: parentTable,
      childTablesByFieldname: childTablesByFieldname,
      response: response,
      sent: sent,
      attachmentsDeferredFor: attachmentsDeferredFor,
      stuckAttachment: stuckAttachment,
    ),
  );

  /// Keeps a document that the user saved again while its DELETE, [row], was on
  /// the way. The server no longer has it, so that save has to create it.
  /// Returns false when there is no such save.
  static Future<bool> _createAgainIfSavedSince(
    Transaction txn,
    OutboxRow row,
    String parentTable,
  ) async {
    final savedSince = await txn.update(
      'outbox',
      <String, Object?>{'operation': OutboxOperation.insert.wireName},
      where:
          'doctype = ? AND mobile_uuid = ? AND id > ? AND operation IN (?, ?)',
      whereArgs: [
        row.doctype,
        row.mobileUuid,
        row.id,
        OutboxOperation.insert.wireName,
        OutboxOperation.update.wireName,
      ],
    );
    if (savedSince == 0) return false;
    await txn.update(
      parentTable,
      <String, Object?>{
        'server_name': null,
        'push_base_payload': null,
        'sync_op': OutboxOperation.insert.wireName,
      },
      where: 'mobile_uuid = ?',
      whereArgs: [row.mobileUuid],
    );
    await txn.delete(
      'outbox',
      where: 'doctype = ? AND mobile_uuid = ? AND id <= ?',
      whereArgs: [row.doctype, row.mobileUuid, row.id],
    );
    return true;
  }

  /// Apply using a caller-supplied transaction. PushEngine's WriteQueue
  /// path uses this so we don't nest `db.transaction(...)` (sqflite would
  /// deadlock).
  ///
  /// [sent] is the document as this push sent it
  /// ([PayloadSerializer.snapshotForBase]), null when it sent only the name.
  /// It becomes the base of an edit made in the meantime: what differs from it
  /// is what the user changed since. The server's reply cannot tell, because
  /// the server may have filled in values itself.
  ///
  /// [attachmentsDeferredFor] is the document's meta when it was sent without
  /// its attachments, otherwise null. [stuckAttachment] says why one of them
  /// did not upload. Returns true when the row was re-queued to carry them in
  /// the next pass.
  static Future<bool> applyInTxn({
    required Transaction txn,
    required OutboxRow row,
    required String parentTable,
    required Map<String, String> childTablesByFieldname,
    required Map<String, dynamic> response,
    Map<String, Object?>? sent,
    DocTypeMeta? attachmentsDeferredFor,
    String? stuckAttachment,
  }) async {
    // DELETE: server sends no body. Hard-delete the local mirror and outbox
    // row — the tombstone is no longer needed once the server confirms.
    if (row.operation == OutboxOperation.delete) {
      if (await _createAgainIfSavedSince(txn, row, parentTable)) return false;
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
      // With everything else queued for it, for example an edit the server
      // refused while the user deleted the document. It could never be sent.
      await txn.delete(
        'outbox',
        where: 'doctype = ? AND mobile_uuid = ?',
        whereArgs: [row.doctype, row.mobileUuid],
      );
      return false;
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

    // Are any other non-done outbox rows pending for this uuid? If so,
    // leave sync_status='dirty' so the next push picks them up — flipping
    // to 'synced' would falsely advertise the doc is in sync with the
    // server while local edits remain queued. Spec §"In-flight collision
    // handling".
    final more = await txn.rawQuery(
      '''
      SELECT operation FROM outbox
       WHERE doctype = ?
         AND mobile_uuid = ?
         AND id != ?
         AND state IN (?, ?, ?, ?, ?)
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
    // Checked here, not when the document was sent: the user may have removed
    // the attachment, edited the document or deleted it while it was in flight.
    // A newer save already has its own row, which will carry the attachments.
    final requeueForAttachments =
        attachmentsDeferredFor != null &&
        !more.any(
          (r) => const {'INSERT', 'UPDATE', 'DELETE'}.contains(r['operation']),
        ) &&
        (await PendingAttachmentDao(
          txn,
        ).findUnresolvedForTopParent(row.mobileUuid)).isNotEmpty;
    final hasMore = more.isNotEmpty || requeueForAttachments;

    // Saved again while its create was on the way: that save saw no server name
    // and queued a second INSERT. The document exists now, so it is an UPDATE.
    // As an INSERT it would be answered with the existing document and the edit
    // would be dropped.
    final promoted =
        row.operation == OutboxOperation.insert &&
        await txn.update(
              'outbox',
              <String, Object?>{'operation': OutboxOperation.update.wireName},
              where:
                  'doctype = ? AND mobile_uuid = ? AND id != ? '
                  'AND operation = ?',
              whereArgs: [
                row.doctype,
                row.mobileUuid,
                row.id,
                OutboxOperation.insert.wireName,
              ],
            ) >
            0;

    // Frappe assigns `owner` / `creation` on insert and `modified_by` on every
    // save, and the push response is the first place a client legitimately
    // learns the AUTHORITATIVE values for a doc it just created.
    //
    // A device-created row already carries a local PREDICTION of these fields
    // (`LocalWriter._resolveParentAudit` stamps the session user + now, so the
    // creator's own `owner = <me>` list works before any sync). This writeback
    // replaces that prediction with the server's own values the moment the push
    // succeeds, instead of leaving it to stand until the next full pull. If the
    // server ever disagrees with the prediction — e.g. a server-side hook
    // reassigns `owner` — this is what converges the mirror.
    // Written regardless of [hasMore]: queued local edits can never change
    // these fields, so the server's value is correct either way.
    //
    // Deliberately UNLIKE `PullApply._copyServerAuditFields`, which keys off
    // `containsKey` and therefore copies an explicit null: here an omitted key
    // (or a null/empty value) is SKIPPED. A lean update response that does not
    // echo these must not blank what an earlier pull correctly persisted.
    // `?.toString()` rather than `as String?` — a non-string value from a
    // custom controller must not raise a TypeError inside the push writeback.
    final auditValues = <String, Object?>{};
    for (final col in serverAuditColumnNames) {
      final value = response[col]?.toString();
      if (value == null || value.isEmpty) continue;
      auditValues[col] = value;
    }
    if (auditValues.isNotEmpty) {
      // These columns are emitted by `buildParentSchemaDDL` and backfilled by
      // `AppDatabase._migrateV5ToV6` + `reconcileParentTableForMeta`, so they
      // are present in practice. But a table provisioned outside those paths
      // would make the UPDATE below throw `no such column`, rolling back the
      // ENTIRE writeback and leaving the outbox row to re-push a document the
      // server already accepted — far worse than a missing `owner`. Filter
      // against the live schema, the same guard PushEngine's merge path uses.
      // One PRAGMA (an in-memory schema read), and only when the response
      // actually carried something to write.
      final tableCols = (await txn.rawQuery(
        'PRAGMA table_info("$parentTable")',
      )).map((r) => r['name'] as String?).toSet();
      auditValues.removeWhere((col, _) => !tableCols.contains(col));
    }

    await txn.update(
      parentTable,
      <String, Object?>{
        'server_name': serverName,
        'modified': serverModified,
        // Deleted while this was on its way: it stays hidden until the DELETE
        // has gone too.
        if (!more.any((r) => r['operation'] == 'DELETE'))
          'sync_status': hasMore ? 'dirty' : 'synced',
        if (!hasMore) 'sync_error': null,
        if (!hasMore) 'error_code': null,
        if (!hasMore) 'push_base_payload': null,
        if (more.isNotEmpty && sent != null)
          'push_base_payload': jsonEncode(sent),
        if (promoted) 'sync_op': OutboxOperation.update.wireName,
        'sync_attempts': 0,
        ...auditValues,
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
          updated = await txn.update(
            tableName,
            values,
            where: 'parent_uuid = ? AND parentfield = ? AND idx = ?',
            whereArgs: [row.mobileUuid, fieldname, pos],
          );
        }
        if (updated == 0) {
          // Neither the mobile_uuid match nor the positional fallback found a
          // local row — the server echoed a child we cannot tie back to local
          // state (mobile_uuid not round-tripped AND response order diverged
          // from local idx). Its server_name writeback is dropped, so the row
          // looks unsynced and re-pushes next drain. Should never happen for a
          // row the server just echoed; surface it instead of failing silently
          // (PR#36 round-4 H2).
          debugPrint(
            'ResponseWriteback: no local row matched server child '
            "'${cm['name']}' (parentfield=$fieldname, pos=$pos, "
            'mobile_uuid=$childMobileUuid) under parent ${row.mobileUuid}; '
            'server_name writeback dropped — row will re-push next sync.',
          );
        }
      }
    }

    if (requeueForAttachments) {
      // What the server now holds is the merge base for the attachments push:
      // this row, minus the attachments the server has not seen.
      final accepted = (await txn.query(
        parentTable,
        where: 'mobile_uuid = ?',
        whereArgs: [row.mobileUuid],
        limit: 1,
      )).first;
      final base = await PayloadSerializer.snapshotForBase(
        txn,
        accepted,
        attachmentsDeferredFor,
      );
      base[kSentAttachmentsKey] = [
        for (final a in await PendingAttachmentDao(
          txn,
        ).findAllForTopParent(row.mobileUuid))
          if (a.serverFileUrl != null) a.id,
      ];
      await txn.update(
        parentTable,
        <String, Object?>{
          'sync_op': kSyncOpAttachments,
          'push_base_payload': jsonEncode(base),
        },
        where: 'mobile_uuid = ?',
        whereArgs: [row.mobileUuid],
      );
      await txn.update(
        'outbox',
        <String, Object?>{
          'operation': OutboxOperation.update.wireName,
          'state': stuckAttachment == null
              ? OutboxState.pending.wireName
              : OutboxState.blocked.wireName,
          'error_code': null,
          'error_message': stuckAttachment,
        },
        where: 'id = ?',
        whereArgs: [row.id],
      );
      return stuckAttachment == null;
    }

    // Outbox holds only owed-to-server work (Invariant 2). Delete the
    // row outright instead of marking it `done`.
    await txn.delete('outbox', where: 'id = ?', whereArgs: [row.id]);
    return false;
  }
}
