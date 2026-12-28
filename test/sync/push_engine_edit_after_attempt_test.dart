import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/api/create_idempotency.dart';
import 'package:frappe_mobile_sdk/src/concurrency/concurrency_pool.dart';
import 'package:frappe_mobile_sdk/src/database/daos/doctype_meta_dao.dart';
import 'package:frappe_mobile_sdk/src/database/daos/outbox_dao.dart';
import 'package:frappe_mobile_sdk/src/database/daos/pending_attachment_dao.dart';
import 'package:frappe_mobile_sdk/src/database/schema/parent_schema.dart';
import 'package:frappe_mobile_sdk/src/database/schema/system_tables.dart';
import 'package:frappe_mobile_sdk/src/models/doc_field.dart';
import 'package:frappe_mobile_sdk/src/models/doc_type_meta.dart';
import 'package:frappe_mobile_sdk/src/models/outbox_row.dart';
import 'package:frappe_mobile_sdk/src/services/local_writer.dart';
import 'package:frappe_mobile_sdk/src/sync/idempotency_strategy.dart';
import 'package:frappe_mobile_sdk/src/sync/push_engine.dart';
import 'package:frappe_mobile_sdk/src/sync/push_error.dart';
import 'package:frappe_mobile_sdk/src/sync/sync_state_notifier.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// A new document is saved again after its first version may have reached the
/// server. The second version must arrive too.
void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late Database db;
  late OutboxDao outbox;
  late DoctypeMetaDao metaDao;

  final meta = DocTypeMeta(
    name: 'Customer',
    fields: [
      DocField(fieldname: 'customer_name', fieldtype: 'Data', label: 'Name'),
    ],
  );

  setUp(() async {
    db = await databaseFactory.openDatabase(inMemoryDatabasePath);
    await db.execute('''
      CREATE TABLE doctype_meta (
        doctype TEXT PRIMARY KEY,
        modified TEXT,
        serverModifiedAt TEXT,
        isMobileForm INTEGER NOT NULL DEFAULT 0,
        metaJson TEXT NOT NULL,
        groupName TEXT,
        sortOrder INTEGER
      )
    ''');
    for (final s in [
      ...doctypeMetaExtensionsDDL(),
      ...systemTablesDDL(),
      ...buildParentSchemaDDL(meta, tableName: 'docs__customer'),
    ]) {
      await db.execute(s);
    }
    await db.insert('doctype_meta', {
      'doctype': 'Customer',
      'metaJson': '{}',
      'isMobileForm': 0,
      'table_name': 'docs__customer',
    });
    outbox = OutboxDao(db);
    metaDao = DoctypeMetaDao(db);
  });

  tearDown(() async => db.close());

  PushEngine buildEngine(PushHttpSendFn send) => PushEngine(
    db: db,
    outboxDao: outbox,
    attachmentDao: PendingAttachmentDao(db),
    metaDao: metaDao,
    pool: ConcurrencyPool(maxConcurrent: 1),
    notifier: SyncStateNotifier(),
    idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
    metaResolver: (_) async => meta,
    childMetaResolver: (dt) async =>
        DocTypeMeta(name: dt, isTable: true, fields: const []),
    send: send,
    serverFetcher: (_, _) async => throw StateError('not expected'),
    resolveServerName: (_, _) async => null,
    attachmentUploader:
        (file, {doctype, docname, fileName, isPrivate = true}) =>
            throw UnimplementedError(),
    attachmentBackoff: const [Duration.zero],
    networkBackoff: const [],
  );

  /// As `OfflineRepository.saveDocument` does for a document that has no
  /// server name yet.
  Future<void> save(String name) => db.transaction((txn) async {
    await LocalWriter(db, (_) async => meta).writeParentInTxn(
      txn: txn,
      parentDoctype: 'Customer',
      parentMeta: meta,
      mobileUuid: 'u',
      data: {'customer_name': name},
      syncOp: 'INSERT',
    );
    await OutboxDao(txn).recordSave(
      doctype: 'Customer',
      mobileUuid: 'u',
      operation: OutboxOperation.insert,
    );
  });

  Future<Map<String, Object?>> local() async =>
      (await db.query('docs__customer')).single;

  test(
    'saved again while the create was in flight: sent as an update',
    () async {
      final sent = <(String, Object?, String?)>[];
      final arrived = Completer<void>();
      final answer = Completer<void>();
      final engine = buildEngine((method, payload, serverName) async {
        sent.add((method, payload['customer_name'], serverName));
        if (method == 'POST') {
          arrived.complete();
          await answer.future;
        }
        return {'name': 'CUST-1', 'modified': '2026-01-01 00:00:00'};
      });

      await save('first');
      final running = engine.runOnce();
      await arrived.future;
      await save('second');
      answer.complete();
      await running;
      await engine.runOnce();

      expect(sent, [('POST', 'first', null), ('PUT', 'second', 'CUST-1')]);
      expect(await db.query('outbox'), isEmpty);
      expect((await local())['customer_name'], 'second');
      expect((await local())['sync_status'], 'synced');
    },
  );

  test('saved again after the answer was lost: the edit follows', () async {
    final sent = <(String, Object?, String?)>[];
    var answers = false;
    final engine = buildEngine((method, payload, serverName) async {
      sent.add((method, payload['customer_name'], serverName));
      if (!answers) throw NetworkError(message: 'answer lost');
      final saved = {'name': 'CUST-1', 'modified': '2026-01-01 00:00:00'};
      return method == 'POST' ? asResolvedExisting(saved) : {...saved};
    });

    await save('first');
    await engine.runOnce();
    await save('second');
    answers = true;
    await engine.runOnce();
    await engine.runOnce();

    expect(sent, [
      ('POST', 'first', null),
      ('POST', 'second', null),
      ('PUT', 'second', 'CUST-1'),
    ]);
    expect(await db.query('outbox'), isEmpty);
    expect((await local())['sync_status'], 'synced');
  });

  Future<void> resetToPending() async {
    final row = (await db.query('outbox')).single;
    await outbox.resetToPending(row['id']! as int);
  }

  test('not edited since the lost answer: nothing is sent twice', () async {
    final sent = <String>[];
    var answers = false;
    final engine = buildEngine((method, payload, serverName) async {
      sent.add(method);
      if (!answers) throw NetworkError(message: 'answer lost');
      return asResolvedExisting({'name': 'CUST-1', 'modified': '2026-01-01'});
    });

    await save('first');
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await engine.runOnce();
    await resetToPending();
    answers = true;
    await engine.runOnce();
    await engine.runOnce();

    expect(sent, ['POST', 'POST']);
    expect((await local())['sync_status'], 'synced');
  });

  test(
    'corrected after a refusal: one create, and no update after it',
    () async {
      final sent = <String>[];
      var refuses = true;
      final engine = buildEngine((method, payload, serverName) async {
        sent.add(method);
        if (refuses) throw ServerRejection(status: 417, rawBody: 'no');
        return {'name': 'CUST-1', 'modified': '2026-01-01 00:00:00'};
      });

      await save('first');
      await engine.runOnce();
      await save('second');
      refuses = false;
      await engine.runOnce();
      await engine.runOnce();

      expect(sent, ['POST', 'POST'], reason: 'a user may create and not write');
      expect((await local())['sync_status'], 'synced');
    },
  );
}
