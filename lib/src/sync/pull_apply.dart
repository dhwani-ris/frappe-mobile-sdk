import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../database/field_type_mapping.dart';
import '../database/normalize_for_search.dart';
import '../database/schema/system_columns.dart';
import '../database/table_name.dart';
import '../models/doc_type_meta.dart';
import 'child_table_info.dart';

/// Frappe returns `modified` as `"YYYY-MM-DD HH:MM:SS.ffffff"` with no
/// timezone suffix. `DateTime.tryParse` interprets such tz-naive strings
/// as device-local time, which makes any cross-call comparison brittle:
/// DST transitions, device tz changes, or future code that compares
/// against `DateTime.now().toUtc()` will all drift. Normalize to UTC
/// explicitly by appending `Z` when no offset is present.
@visibleForTesting
String? parseFrappeUtcStringForTest(String? raw) {
  if (raw == null || raw.isEmpty) return null;
  return _asUtc(raw);
}

DateTime? _parseFrappeUtc(String? raw) {
  if (raw == null || raw.isEmpty) return null;
  return DateTime.tryParse(_asUtc(raw));
}

String _asUtc(String raw) {
  // Already has a timezone designator?
  if (raw.endsWith('Z')) return raw;
  if (raw.contains('+')) return raw;
  if (RegExp(r'-\d{2}:\d{2}$').hasMatch(raw)) return raw;
  // Date-only string (e.g. `2026-02-01`) — Dart's DateTime.tryParse
  // rejects `YYYY-MM-DDZ`, so leave as-is. Two such strings still order
  // consistently because both parse with the same local-midnight offset.
  if (!raw.contains(':')) return raw;
  return '${raw}Z';
}

/// System columns that the per-doctype mirror manages itself. A meta field
/// that shares one of these names (e.g. `mobile_uuid` exposed for L2
/// idempotency, or Frappe's stock `modified` / `docstatus`) must not be
/// allowed to overwrite the system-set value during the meta loop --
/// `mobile_uuid` is the local PK and would PK-collide on the next empty
/// string the server returns. Sourced from
/// `database/schema/system_columns.dart` so all three writers (DDL, form-save,
/// pull-apply) cannot drift apart.
const _systemParentColumnNames = systemParentColumnNames;

/// System columns the child mirror manages itself. Same rationale.
const _systemChildColumnNames = systemChildColumnNames;

/// Parent `sync_status` values that mean "local has unpushed work". When a
/// pulled row's local copy is in any of these states, [PullApply] preserves
/// the local payload (and its child rows -- see the C3 gate at the
/// child-wipe site below) instead of overwriting with the server snapshot.
/// Children deliberately have no `sync_status` column of their own; they
/// inherit the parent's state via this gate.
const _locallyDirtyStatuses = <String>[
  'dirty',
  'failed',
  'conflict',
  'blocked',
];

/// Back-compat alias for [ChildTableInfo]. Retained so existing call
/// sites (`offline_repository.dart`, `pull_engine.dart`, the test suite)
/// keep compiling after the M1/D2 consolidation.
typedef PullApplyChildInfo = ChildTableInfo;

/// Applies a fetched page of rows transactionally. Spec §5.1.
///
/// For each row:
/// 1. Look up by `server_name`. If existing row has
///    `sync_status IN (dirty, failed, conflict)` and the server has
///    advanced, flag as `conflict` and preserve the local payload — the
///    push engine handles resolution.
/// 2. Otherwise UPSERT, preserving `mobile_uuid` if already assigned.
/// 3. For each child-table field declared in [childMetasByFieldname],
///    fully replace the parent's children: delete all rows for that
///    `(parent_uuid, parentfield)` slot, then insert the new list with
///    fresh `idx` values.
/// 4. `__norm` columns are populated for title_field + every searchField.
/// 5. `__is_local` is set to 0 for every Link field on the row (server
///    values are not local UUIDs).
class PullApply {
  /// Apply a page in a fresh `db.transaction(...)`. Used by callers that
  /// don't have a transaction in hand (e.g. unit tests, single-shot
  /// applies). PullEngine routes through [WriteQueue] in production, which
  /// calls [applyPageInTxn] directly.
  static Future<void> applyPage({
    required Database db,
    required DocTypeMeta parentMeta,
    required String parentTable,
    required Map<String, PullApplyChildInfo> childMetasByFieldname,
    required List<Map<String, dynamic>> rows,
  }) async {
    await db.transaction((txn) async {
      await applyPageInTxn(
        txn: txn,
        parentMeta: parentMeta,
        parentTable: parentTable,
        childMetasByFieldname: childMetasByFieldname,
        rows: rows,
      );
    });
  }

  /// Apply a page using a caller-supplied transaction. Use this when a
  /// surrounding [WriteQueue] already has an active transaction so we
  /// don't nest `db.transaction(...)` calls (sqflite would deadlock).
  static Future<void> applyPageInTxn({
    required Transaction txn,
    required DocTypeMeta parentMeta,
    required String parentTable,
    required Map<String, PullApplyChildInfo> childMetasByFieldname,
    required List<Map<String, dynamic>> rows,
  }) async {
    final uuidGen = const Uuid();
    final parentNormFields = parentMeta.normFieldNames;

    for (final r in rows) {
      final serverName = r['name'] as String?;
      if (serverName == null) continue;

      final existing = await txn.query(
        parentTable,
        columns: ['mobile_uuid', 'sync_status', 'modified'],
        where: 'server_name = ?',
        whereArgs: [serverName],
        limit: 1,
      );

      // Tombstoned rows never resurrect — local DELETE is queued in
      // outbox waiting to push. Skip silently; once the DELETE outbox
      // row drains, the row is hard-deleted server-side too.
      if (existing.isNotEmpty && existing.first['sync_status'] == 'deleted') {
        continue;
      }
      if (existing.isNotEmpty &&
          _locallyDirtyStatuses.contains(existing.first['sync_status'])) {
        // Spec §5.1 requires "server has advanced" before flagging a
        // conflict. Cursor filtering normally guarantees this, but
        // defending here prevents spurious conflicts on initial sync,
        // cursor reset, and look-ahead pages where a row may resurface
        // with the same `modified` we already hold.
        final storedModified = _parseFrappeUtc(
          existing.first['modified'] as String?,
        );
        final incomingModified = _parseFrappeUtc(r['modified'] as String?);
        final serverAdvanced =
            incomingModified != null &&
            (storedModified == null ||
                incomingModified.isAfter(storedModified));
        if (serverAdvanced) {
          await txn.update(
            parentTable,
            <String, Object?>{
              'sync_status': 'conflict',
              'sync_error': 'server_modified=${r['modified'] ?? ''}',
            },
            where: 'mobile_uuid = ?',
            whereArgs: [existing.first['mobile_uuid']],
          );
        }
        continue;
      }

      var holdsRow = existing.isNotEmpty;
      final String uuid;
      if (holdsRow) {
        uuid = existing.first['mobile_uuid'] as String;
      } else {
        final ghost = await _pendingInsertHolding(
          txn,
          parentTable,
          r['mobile_uuid'],
        );
        if (ghost == null) {
          uuid = await _uuidForNewRow(
            txn,
            parentTable,
            r['mobile_uuid'],
            uuidGen,
          );
        } else {
          // The phone's own INSERT, committed on the server but never
          // acknowledged: link it rather than mint a second row (SPEC-0030
          // v1.1 H1).
          final takeSnapshot = await _linkGhostCommit(
            txn: txn,
            parentTable: parentTable,
            doctype: parentMeta.name,
            local: ghost,
            serverName: serverName,
            serverModified: r['modified'] as String?,
          );
          if (!takeSnapshot) continue;
          uuid = ghost['mobile_uuid'] as String;
          holdsRow = true;
        }
      }

      final nowMs = DateTime.now().toUtc().millisecondsSinceEpoch;
      final parentRow = <String, Object?>{
        'mobile_uuid': uuid,
        'server_name': serverName,
        'sync_status': 'synced',
        // Mirror server-side docstatus/modified; the meta loop below skips
        // these so a duplicate field declaration cannot reach back and
        // clobber the values we set here.
        'docstatus': r['docstatus'] ?? 0,
        'modified': r['modified'],
        'local_modified': nowMs,
        'pulled_at': nowMs,
      };

      for (final f in parentMeta.fields) {
        final name = f.fieldname;
        final type = f.fieldtype;
        if (name == null) continue;
        if (type == 'Table' || type == 'Table MultiSelect') continue;
        if (sqliteColumnTypeFor(type) == null) continue;
        if (_systemParentColumnNames.contains(name)) continue;
        final v = r[name];
        parentRow[name] = v;
        if (isLinkFieldType(type)) {
          parentRow['${name}__is_local'] = 0;
        }
        if (parentNormFields.contains(name) &&
            sqliteColumnTypeFor(type) == 'TEXT') {
          parentRow['${name}__norm'] = normalizeForSearch(v?.toString());
        }
      }

      if (!holdsRow) {
        await txn.insert(parentTable, parentRow);
      } else {
        await txn.update(
          parentTable,
          parentRow,
          where: 'mobile_uuid = ?',
          whereArgs: [uuid],
        );
      }

      // C3 gate: the child wipe below is only reached when the parent's
      // local `sync_status` is NOT in `_locallyDirtyStatuses` -- the early
      // `continue` above filters dirty/failed/conflict/blocked parents
      // before we get here. Children inherit the parent's status (see
      // `child_schema.dart`), so a dirty parent shields its child rows from
      // the pull's destructive replace. Do not introduce a code path that
      // reaches this loop with a locally-dirty parent.
      for (final entry in childMetasByFieldname.entries) {
        final fieldname = entry.key;
        final childInfo = entry.value;
        final childTable = normalizeDoctypeTableName(childInfo.doctype);
        final list = (r[fieldname] as List?) ?? const [];

        // Snapshot existing local children before the wipe so we can
        // preserve their mobile_uuid. Cross-doc Link fields point at
        // this uuid; a fresh v4 on every re-pull orphans them.
        // Priority: server_name → mobile_uuid → position (0-based).
        final existingChildren = await txn.query(
          childTable,
          columns: ['mobile_uuid', 'server_name'],
          where: 'parent_uuid = ? AND parentfield = ?',
          whereArgs: [uuid, fieldname],
          orderBy: 'idx ASC',
        );
        final byServerName = <String, String>{};
        final byPosition = <int, String>{};
        final localUuids = <String>{};
        for (var i = 0; i < existingChildren.length; i++) {
          final ec = existingChildren[i];
          final mu = ec['mobile_uuid'] as String?;
          if (mu == null || mu.isEmpty) continue;
          byPosition[i] = mu;
          localUuids.add(mu);
          final sn = ec['server_name'] as String?;
          if (sn != null && sn.isNotEmpty) byServerName[sn] = mu;
        }

        await txn.delete(
          childTable,
          where: 'parent_uuid = ? AND parentfield = ?',
          whereArgs: [uuid, fieldname],
        );

        for (var idx = 0; idx < list.length; idx++) {
          final cr = Map<String, dynamic>.from(list[idx] as Map);
          // `.toString()`, NOT `as String?`. A child doctype declared with
          // `autoname: "autoincrement"` — a normal Frappe naming mode — gets an
          // INTEGER primary key, so `name` arrives as a JSON number and a hard
          // cast throws:
          //
          //   type 'int' is not a subtype of type 'String?' in type cast
          //
          // That kills the whole doctype's pull, not just the row, so the
          // doctype never completes and the first-sync screen reports it as a
          // required item that did not finish. Observed on staging 2026-07-30:
          // the PM could not sync Livelihood Application or Livelihood Goat
          // Purchase Followup at all, because their Table MultiSelect children
          // (Goat Training Item / Goat Sex Item / Market Channel Item) are all
          // `autoincrement`. It was dormant until those tables held their first
          // row — which is why it appeared the day Livelihood was first tested.
          //
          // The very next line already does this for `mobile_uuid`; `name` was
          // simply missed. `server_name` downstream is a TEXT column, so the
          // string form is what the local schema wants anyway.
          final serverChildName = cr['name']?.toString();
          final rawChildUuid = cr['mobile_uuid']?.toString();
          final hasRawUuid = rawChildUuid != null && rawChildUuid.isNotEmpty;
          String? preserved;
          if (serverChildName != null && serverChildName.isNotEmpty) {
            preserved = byServerName[serverChildName];
          }
          if (preserved == null &&
              hasRawUuid &&
              localUuids.contains(rawChildUuid)) {
            preserved = rawChildUuid;
          }
          preserved ??= byPosition[idx];
          final childUuid =
              preserved ?? (hasRawUuid ? rawChildUuid : uuidGen.v4());
          final childRow = <String, Object?>{
            'mobile_uuid': childUuid,
            'server_name': serverChildName,
            'parent_uuid': uuid,
            'parent_doctype': parentMeta.name,
            'parentfield': fieldname,
            'idx': idx,
            'modified': cr['modified'] as String?,
          };
          for (final cf in childInfo.meta.fields) {
            final cn = cf.fieldname;
            final ct = cf.fieldtype;
            if (cn == null) continue;
            if (sqliteColumnTypeFor(ct) == null) continue;
            if (_systemChildColumnNames.contains(cn)) continue;
            childRow[cn] = cr[cn];
            if (isLinkFieldType(ct)) {
              childRow['${cn}__is_local'] = 0;
            }
          }
          await txn.insert(childTable, childRow);
        }
      }
    }
  }

  /// The local row holding the server's `mobile_uuid` when that row has no
  /// `server_name` — the phone's own INSERT that has not been acknowledged.
  /// Null when the uuid is empty, unheld, or held by a row the server already
  /// named (a different record; [_uuidForNewRow] gives the pulled row a v4).
  static Future<Map<String, Object?>?> _pendingInsertHolding(
    Transaction txn,
    String parentTable,
    Object? serverUuid,
  ) async {
    final candidate = serverUuid is String ? serverUuid.trim() : '';
    if (candidate.isEmpty) return null;
    final rows = await txn.query(
      parentTable,
      columns: ['mobile_uuid', 'server_name', 'local_modified', 'last_attempt_at'],
      where: 'mobile_uuid = ?',
      whereArgs: [candidate],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final held = rows.first['server_name'] as String?;
    return (held == null || held.isEmpty) ? rows.first : null;
  }

  /// Links the phone's own unacknowledged INSERT ([local]) to the server row
  /// [serverName] that the pull just found carrying the same `mobile_uuid`.
  ///
  /// Its POST timed out but committed (a "ghost commit"). Minting a v4 for
  /// the pulled row made a second local row for one record, and the push then
  /// adopted [serverName] into [local], breaking the unique `server_name`
  /// index for ever (SPEC-0030 v1.1 H1). Three cases, by what the outbox says:
  ///
  ///   * an INSERT is `in_flight` right now — only `server_name` is set; the
  ///     running push concludes it (its lookup or the server's idempotent
  ///     insert returns this same row). Returns false.
  ///   * the record was edited after its last dispatch (`local_modified >
  ///     last_attempt_at`, no dispatch recorded, or a non-INSERT row queued) —
  ///     the local values are kept, `modified` takes the server's so
  ///     `check_if_latest` passes, and the INSERT becomes a pending UPDATE of
  ///     the server row. Returns false.
  ///   * otherwise what the server holds is what this phone sent — the
  ///     outbox rows are dropped and the caller overwrites the row with the
  ///     server snapshot as `synced`. Returns true.
  static Future<bool> _linkGhostCommit({
    required Transaction txn,
    required String parentTable,
    required String doctype,
    required Map<String, Object?> local,
    required String serverName,
    required String? serverModified,
  }) async {
    final uuid = local['mobile_uuid'] as String;
    final queued = await txn.query(
      'outbox',
      columns: ['id', 'operation', 'state'],
      where: 'doctype = ? AND mobile_uuid = ?',
      whereArgs: [doctype, uuid],
    );
    final inFlight = queued.any((q) => q['state'] == 'in_flight');
    if (inFlight) {
      await txn.update(
        parentTable,
        <String, Object?>{'server_name': serverName},
        where: 'mobile_uuid = ?',
        whereArgs: [uuid],
      );
      return false;
    }
    bool isInsert(Map<String, Object?> q) =>
        q['operation'].toString().toUpperCase() == 'INSERT';
    final lastAttempt = local['last_attempt_at'] as int?;
    final localModified = local['local_modified'] as int? ?? 0;
    final editsPending =
        lastAttempt == null ||
        localModified > lastAttempt ||
        queued.any((q) => !isInsert(q));
    if (!editsPending) {
      await txn.delete(
        'outbox',
        where: 'doctype = ? AND mobile_uuid = ?',
        whereArgs: [doctype, uuid],
      );
      return true;
    }
    await txn.update(
      parentTable,
      <String, Object?>{
        'server_name': serverName,
        'modified': serverModified,
        'sync_status': 'dirty',
      },
      where: 'mobile_uuid = ?',
      whereArgs: [uuid],
    );
    final hasUpdateQueued = queued.any((q) => !isInsert(q));
    for (final q in queued.where(isInsert)) {
      if (hasUpdateQueued) {
        // An UPDATE already carries the edits; the INSERT is now redundant.
        await txn.delete('outbox', where: 'id = ?', whereArgs: [q['id']]);
      } else {
        await txn.update(
          'outbox',
          <String, Object?>{
            'operation': 'UPDATE',
            'state': 'pending',
            'error_code': null,
            'error_message': null,
            'attempts': 0,
          },
          where: 'id = ?',
          whereArgs: [q['id']],
        );
      }
    }
    return false;
  }

  /// The `mobile_uuid` for a parent row this device has never held.
  ///
  /// Takes the server's own `mobile_uuid` when it is non-empty and no local
  /// row of this doctype already holds it; otherwise a fresh v4, as before.
  /// A fresh v4 for every pulled row meant the next push of that record sent a
  /// uuid the server had never seen and overwrote its own (SPEC-0030 D; 1,384
  /// uuid rewrites on prod). The uniqueness guard matters because the server
  /// does hold duplicate rows sharing one uuid, and `mobile_uuid` is this
  /// table's primary key; the second such row keeps getting a v4.
  static Future<String> _uuidForNewRow(
    Transaction txn,
    String parentTable,
    Object? serverUuid,
    Uuid uuidGen,
  ) async {
    final candidate = serverUuid is String ? serverUuid.trim() : '';
    if (candidate.isEmpty) return uuidGen.v4();
    final taken = await txn.query(
      parentTable,
      columns: ['mobile_uuid'],
      where: 'mobile_uuid = ?',
      whereArgs: [candidate],
      limit: 1,
    );
    return taken.isEmpty ? candidate : uuidGen.v4();
  }
}
