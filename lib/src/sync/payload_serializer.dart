import 'package:sqflite/sqflite.dart';

import '../database/field_type_mapping.dart';
import '../database/schema/system_columns.dart';
import '../database/sqlite_utils.dart';
import '../database/table_name.dart';
import '../models/doc_type_meta.dart';
import '../utils/attachment_paths.dart';

/// Serializes a `docs__<doctype>` row into the canonical user-fields-only
/// shape used by [ThreeWayMerge] base snapshots and by [PayloadAssembler]
/// when assembling outbound payloads.
///
/// Drops SDK-internal sync metadata, transient bookkeeping columns, and
/// the `*__norm` / `*__is_local` companion columns. KEEPS `docstatus`
/// and `modified` because Frappe needs both on UPDATE/SUBMIT/CANCEL.
/// KEEPS every user field declared on [meta].
///
/// The result is suitable both as a `ThreeWayMerge.mergeFields` `base`
/// and as the parent-field portion of a Frappe payload, so the merge
/// base and the eventual push body are byte-comparable.
class PayloadSerializer {
  /// Columns excluded from outbound payloads. Sourced from the shared
  /// [systemSyncMetadataColumnNames] so this strip-decision and the one
  /// in `PayloadAssembler` cannot drift apart.
  ///
  /// Note: `docstatus` and `modified` are NOT in this set — they are
  /// genuine Frappe doc fields that the server expects on the wire.
  static const _excludedColumns = systemSyncMetadataColumnNames;

  static Map<String, Object?> serializeForBase(
    Map<String, Object?> row,
    DocTypeMeta meta,
  ) {
    final out = <String, Object?>{};
    for (final entry in row.entries) {
      final key = entry.key;
      if (_excludedColumns.contains(key)) continue;
      if (key.endsWith('__norm')) continue;
      if (key.endsWith('__is_local')) continue;
      final value = entry.value;
      // A file that waits for its upload. The server never has the marker, so
      // to a merge it would look as if the server had removed the file.
      final waits = value is String && value.startsWith(kPendingMarkerPrefix);
      out[key] = waits ? null : value;
    }
    return out;
  }

  /// [serializeForBase], plus an empty list for each Table field that has no
  /// rows on the device. Without it, an empty table looks as if the user had
  /// removed the rows, and the push would delete those on the server.
  static Future<Map<String, Object?>> snapshotForBase(
    DatabaseExecutor db,
    Map<String, Object?> row,
    DocTypeMeta meta,
  ) async {
    final out = serializeForBase(row, meta);
    for (final f in meta.fields) {
      final name = f.fieldname;
      final child = f.options;
      if (name == null || child == null || child.isEmpty) continue;
      if (!isChildTableFieldType(f.fieldtype)) continue;
      final table = normalizeDoctypeTableName(child);
      if (!await sqliteTableExists(db, table)) continue;
      final rows = await db.query(
        table,
        columns: ['mobile_uuid'],
        where: 'parent_uuid = ? AND parentfield = ?',
        whereArgs: [row['mobile_uuid'], name],
        limit: 1,
      );
      if (rows.isEmpty) out[name] = const <Object?>[];
    }
    return out;
  }
}
