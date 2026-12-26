import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/concurrency/concurrency_pool.dart';
import 'package:frappe_mobile_sdk/src/database/app_database.dart';
import 'package:frappe_mobile_sdk/src/database/daos/outbox_dao.dart';
import 'package:frappe_mobile_sdk/src/database/daos/pending_attachment_dao.dart';
import 'package:frappe_mobile_sdk/src/database/schema/child_schema.dart';
import 'package:frappe_mobile_sdk/src/database/schema/parent_schema.dart';
import 'package:frappe_mobile_sdk/src/models/doc_field.dart';
import 'package:frappe_mobile_sdk/src/models/doc_type_meta.dart';
import 'package:frappe_mobile_sdk/src/models/outbox_row.dart';
import 'package:frappe_mobile_sdk/src/sync/idempotency_strategy.dart';
import 'package:frappe_mobile_sdk/src/sync/push_engine.dart';
import 'package:frappe_mobile_sdk/src/sync/push_error.dart';
import 'package:frappe_mobile_sdk/src/sync/sync_state_notifier.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Frappe updates a child row it is sent by name and says nothing when no such
/// row exists, so a name the server has dropped would lose the row.
void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  final parentMeta = DocTypeMeta(
    name: 'Visit',
    fields: [
      DocField(fieldname: 'title', fieldtype: 'Data'),
      DocField(fieldname: 'rows', fieldtype: 'Table', options: 'Visit Row'),
    ],
  );
  final childMeta = DocTypeMeta(
    name: 'Visit Row',
    isTable: true,
    fields: [DocField(fieldname: 'item', fieldtype: 'Data')],
  );

  test('after a conflict, a row the server deleted is sent as new', () async {
    final db = (await AppDatabase.inMemoryDatabase());
    final raw = db.rawDatabase;
    for (final s in [
      ...buildParentSchemaDDL(parentMeta, tableName: 'docs__visit'),
      ...buildChildSchemaDDL(childMeta, tableName: 'docs__visit_row'),
    ]) {
      await raw.execute(s);
    }
    await raw.insert('docs__visit', {
      'mobile_uuid': 'u-1',
      'server_name': 'V-1',
      'sync_status': 'dirty',
      'local_modified': 1,
      'modified': '2026-01-01 00:00:00',
      'title': 'edited here',
      'push_base_payload': jsonEncode({'title': 'before'}),
    });
    for (final (i, name) in ['kept', 'deleted-there'].indexed) {
      await raw.insert('docs__visit_row', {
        'mobile_uuid': 'r-$i',
        'server_name': name,
        'parent_uuid': 'u-1',
        'parent_doctype': 'Visit',
        'parentfield': 'rows',
        'idx': i,
        'item': 'item $i',
      });
    }
    final outbox = OutboxDao(raw);
    await outbox.insertPending(
      doctype: 'Visit',
      mobileUuid: 'u-1',
      operation: OutboxOperation.update,
    );

    final sent = <Map<String, Object?>>[];
    final engine = PushEngine(
      db: raw,
      outboxDao: outbox,
      attachmentDao: PendingAttachmentDao(raw),
      metaDao: db.doctypeMetaDao,
      pool: ConcurrencyPool(maxConcurrent: 1),
      notifier: SyncStateNotifier(),
      idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: true),
      metaResolver: (_) async => parentMeta,
      childMetaResolver: (_) async => childMeta,
      resolveServerName: (_, _) async => null,
      attachmentUploader:
          (file, {doctype, docname, fileName, isPrivate = true}) =>
              throw UnimplementedError(),
      serverFetcher: (_, _) async => {
        'name': 'V-1',
        'modified': '2026-01-02 00:00:00',
        'title': 'before',
        'rows': [
          {'name': 'kept', 'item': 'item 0'},
        ],
      },
      send: (_, payload, _) async {
        sent.add(payload);
        if (sent.length == 1) {
          throw TimestampMismatchError(serverModified: '2026-01-02 00:00:00');
        }
        return {'name': 'V-1', 'modified': '2026-01-03 00:00:00'};
      },
      networkBackoff: const [Duration.zero],
    );
    await engine.runOnce();

    expect(sent, hasLength(2));
    final rows = (sent.last['rows'] as List).cast<Map<String, Object?>>();
    expect(rows.map((r) => r['item']), ['item 0', 'item 1']);
    expect(rows.map((r) => r['name']), ['kept', null]);
  });
}
