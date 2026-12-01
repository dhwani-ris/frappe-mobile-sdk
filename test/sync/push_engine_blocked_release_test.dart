// SPEC-0030 v1.8 §8.10 (P0 D) — a row blocked only because its Link parent
// had no `server_name` yet is released to `pending` at the start of every
// drain, so it syncs once the parent has synced. A row `blocked` for any other
// reason (the app's attachment hold, an attachment upload failure) is never
// touched, and a still-unsynced parent re-blocks the child without a send.
//
// Scaffolding mirrors `push_engine_auto_retry_test.dart`: in-memory
// docs__customer (the parent) + docs__visit (the follow-up linking to it).
import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/sync/push_engine.dart';
import 'package:frappe_mobile_sdk/src/sync/sync_state_notifier.dart';
import 'package:frappe_mobile_sdk/src/sync/idempotency_strategy.dart';
import 'package:frappe_mobile_sdk/src/concurrency/concurrency_pool.dart';
import 'package:frappe_mobile_sdk/src/database/schema/system_tables.dart';
import 'package:frappe_mobile_sdk/src/database/schema/parent_schema.dart';
import 'package:frappe_mobile_sdk/src/database/daos/outbox_dao.dart';
import 'package:frappe_mobile_sdk/src/database/daos/pending_attachment_dao.dart';
import 'package:frappe_mobile_sdk/src/database/daos/doctype_meta_dao.dart';
import 'package:frappe_mobile_sdk/src/models/doc_type_meta.dart';
import 'package:frappe_mobile_sdk/src/models/doc_field.dart';
import 'package:frappe_mobile_sdk/src/models/outbox_row.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

DocField f(String n, String t, {String? options}) =>
    DocField(fieldname: n, fieldtype: t, label: n, options: options);

final _metas = <String, DocTypeMeta>{
  'Customer': DocTypeMeta(
    name: 'Customer',
    autoname: 'field:mobile_uuid',
    fields: [f('customer_name', 'Data')],
  ),
  'Visit': DocTypeMeta(
    name: 'Visit',
    autoname: 'field:mobile_uuid',
    fields: [f('customer', 'Link', options: 'Customer'), f('note', 'Data')],
  ),
};

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late Database db;
  late OutboxDao outbox;
  late DoctypeMetaDao metaDao;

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
    for (final s in doctypeMetaExtensionsDDL()) {
      await db.execute(s);
    }
    for (final s in systemTablesDDL()) {
      await db.execute(s);
    }
    for (final e in {
      'Customer': 'docs__customer',
      'Visit': 'docs__visit',
    }.entries) {
      for (final s in buildParentSchemaDDL(_metas[e.key]!, tableName: e.value)) {
        await db.execute(s);
      }
      await db.insert('doctype_meta', {
        'doctype': e.key,
        'metaJson': '{}',
        'isMobileForm': 0,
        'table_name': e.value,
      });
    }
    // The parent (an application) exists locally but has not synced yet.
    await db.insert('docs__customer', {
      'mobile_uuid': 'u-c-1',
      'sync_status': 'dirty',
      'local_modified': 1,
      'customer_name': 'ACME',
    });
    // The follow-up, linking to the parent by its mobile uuid.
    await db.insert('docs__visit', {
      'mobile_uuid': 'u-v-1',
      'sync_status': 'dirty',
      'local_modified': 1,
      'customer': 'u-c-1',
      'customer__is_local': 1,
      'note': 'first visit',
    });
    outbox = OutboxDao(db);
    metaDao = DoctypeMetaDao(db);
  });

  tearDown(() async => db.close());

  PushEngine buildEngine({required PushHttpSendFn send}) {
    return PushEngine(
      db: db,
      outboxDao: outbox,
      attachmentDao: PendingAttachmentDao(db),
      metaDao: metaDao,
      pool: ConcurrencyPool(maxConcurrent: 2),
      notifier: SyncStateNotifier(),
      idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
      metaResolver: (dt) async => _metas[dt]!,
      childMetaResolver: (dt) async =>
          DocTypeMeta(name: dt, isTable: true, fields: const []),
      send: send,
      serverFetcher: (_, _) async =>
          throw StateError('serverFetcher not expected in this test'),
      serverLookupByUuid: null,
      resolveServerName: (doctype, uuid) async {
        final tn = await metaDao.getTableName(doctype);
        if (tn == null) return null;
        final r = await db.query(
          tn,
          columns: ['server_name'],
          where: 'mobile_uuid = ?',
          whereArgs: [uuid],
          limit: 1,
        );
        return r.isEmpty ? null : r.first['server_name'] as String?;
      },
      attachmentUploader:
          (file, {doctype, docname, fileName, isPrivate = true}) =>
              throw UnimplementedError('no attachments in this test'),
      attachmentBackoff: const [Duration.zero, Duration.zero, Duration.zero],
      networkBackoff: const [Duration.zero, Duration.zero, Duration.zero],
    );
  }

  Future<int> queueVisit() => outbox.insertPending(
        doctype: 'Visit',
        mobileUuid: 'u-v-1',
        operation: OutboxOperation.insert,
      );

  Future<void> markParentSynced() => db.update(
        'docs__customer',
        {'server_name': 'CUST-1', 'sync_status': 'synced'},
        where: 'mobile_uuid = ?',
        whereArgs: ['u-c-1'],
      );

  /// Records every send; answers with a server name per doctype.
  PushHttpSendFn recordingSend(List<Map<String, Object?>> sent) {
    return (m, p, sn) async {
      sent.add(Map<String, Object?>.from(p));
      final isVisit = p.containsKey('note');
      return {
        'name': isVisit ? 'VIS-1' : 'CUST-1',
        'modified': '2026-01-01 00:00:00',
      };
    };
  }

  test(
    'SDK_BLOCKED_UPSTREAM_RELEASED: a child blocked by its unsynced parent '
    'is sent on the next drain once the parent has a server_name',
    () async {
      final id = await queueVisit();
      final sent = <Map<String, Object?>>[];

      // Drain 1: the parent has no server_name → the child blocks, no send.
      await buildEngine(send: recordingSend(sent)).runOnce();
      expect(sent, isEmpty);
      expect((await outbox.findById(id))!.state, OutboxState.blocked);

      // The parent syncs (another drain, or a pull).
      await markParentSynced();

      // Drain 2: the child is released, rewritten to the parent's server
      // name, sent once, and its outbox row is done (deleted).
      await buildEngine(send: recordingSend(sent)).runOnce();
      expect(sent, hasLength(1), reason: 'the released child is sent once');
      expect(sent.single['customer'], 'CUST-1');
      expect(await outbox.findById(id), isNull, reason: 'done deletes the row');
      final visit = await db.query('docs__visit');
      expect(visit.single['server_name'], 'VIS-1');
    },
  );

  test(
    'SDK_BLOCKED_UPSTREAM_REBLOCKS: a parent still without a server_name '
    're-blocks the child and nothing is sent early',
    () async {
      final id = await queueVisit();
      final sent = <Map<String, Object?>>[];
      final engine = buildEngine(send: recordingSend(sent));

      for (var i = 0; i < 3; i++) {
        await engine.runOnce();
      }
      expect(sent, isEmpty, reason: 'never sent while the parent is unsynced');
      final row = (await outbox.findById(id))!;
      expect(row.state, OutboxState.blocked);
      expect(row.errorMessage, startsWith('BlockedByUpstream field=customer'));
    },
  );

  test(
    'SDK_BLOCKED_OTHER_REASON_KEPT: a row blocked for any other reason '
    '(app attachment hold, attachment upload failure) is never released',
    () async {
      await markParentSynced();
      final reasons = <String>[
        'attachment_pending',
        'member_edit_pending',
        // AttachmentPipeline's shape: target File + the upload error.
        'BlockedByUpstream field=photo target=File/7 — SocketException: down',
      ];
      final ids = <int>[];
      for (final r in reasons) {
        final id = await queueVisit();
        await outbox.markBlocked(id, reason: r);
        ids.add(id);
      }
      final sent = <Map<String, Object?>>[];
      final engine = buildEngine(send: recordingSend(sent));
      await engine.runOnce();
      await engine.runOnce();

      expect(sent, isEmpty);
      for (var i = 0; i < ids.length; i++) {
        final row = (await outbox.findById(ids[i]))!;
        expect(row.state, OutboxState.blocked, reason: reasons[i]);
        expect(row.errorMessage, reasons[i], reason: 'reason left untouched');
      }
    },
  );

  test(
    'parent and child both pending in one drain: the parent goes first and '
    'the child follows in the same drain (unchanged behaviour)',
    () async {
      final parentId = await outbox.insertPending(
        doctype: 'Customer',
        mobileUuid: 'u-c-1',
        operation: OutboxOperation.insert,
      );
      final childId = await queueVisit();
      final sent = <Map<String, Object?>>[];

      await buildEngine(send: recordingSend(sent)).runOnce();

      expect(sent, hasLength(2));
      expect(sent.first.containsKey('note'), isFalse, reason: 'parent first');
      expect(sent.last['customer'], 'CUST-1');
      expect(await outbox.findById(parentId), isNull);
      expect(await outbox.findById(childId), isNull);
    },
  );
}
