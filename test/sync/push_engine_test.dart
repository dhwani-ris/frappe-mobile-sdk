import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/api/exceptions.dart';
import 'package:frappe_mobile_sdk/src/sync/pull_apply.dart';
import 'package:frappe_mobile_sdk/src/sync/push_engine.dart';
import 'package:frappe_mobile_sdk/src/sync/sync_state_notifier.dart';
import 'package:frappe_mobile_sdk/src/sync/idempotency_strategy.dart';
import 'package:frappe_mobile_sdk/src/sync/push_error.dart';
import 'package:frappe_mobile_sdk/src/concurrency/concurrency_pool.dart';
import 'package:frappe_mobile_sdk/src/concurrency/write_queue.dart';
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
    final m = DocTypeMeta(
      name: 'Customer',
      autoname: 'field:mobile_uuid',
      fields: [f('customer_name', 'Data')],
    );
    for (final s in buildParentSchemaDDL(m, tableName: 'docs__customer')) {
      await db.execute(s);
    }
    await db.insert('doctype_meta', {
      'doctype': 'Customer',
      'metaJson': '{}',
      'isMobileForm': 0,
      'table_name': 'docs__customer',
    });
    await db.insert('docs__customer', {
      'mobile_uuid': 'u-c-1',
      'sync_status': 'dirty',
      'local_modified': 1,
      'customer_name': 'ACME',
    });
    outbox = OutboxDao(db);
    metaDao = DoctypeMetaDao(db);
    await outbox.insertPending(
      doctype: 'Customer',
      mobileUuid: 'u-c-1',
      operation: OutboxOperation.insert,
    );
  });

  tearDown(() async => db.close());

  PushEngine buildEngine({
    required PushHttpSendFn send,
    PushServerFetchFn? serverFetcher,
    PushServerLookupByUuidFn? serverLookupByUuid,
    DocTypeMeta? customMeta,
    IdempotencyStrategy? idempotencyStrategy,
    WriteQueue Function(String doctype)? writeQueueResolver,
    String? Function()? currentUser,
  }) {
    return PushEngine(
      db: db,
      outboxDao: outbox,
      attachmentDao: PendingAttachmentDao(db),
      metaDao: metaDao,
      pool: ConcurrencyPool(maxConcurrent: 2),
      notifier: SyncStateNotifier(),
      idempotencyStrategy:
          idempotencyStrategy ?? IdempotencyStrategy(serverHasDedupHook: false),
      metaResolver: (dt) async =>
          customMeta ??
          DocTypeMeta(
            name: dt,
            autoname: 'field:mobile_uuid',
            fields: [f('customer_name', 'Data')],
          ),
      childMetaResolver: (dt) async =>
          DocTypeMeta(name: dt, isTable: true, fields: const []),
      send: send,
      serverFetcher:
          serverFetcher ??
          (_, _) async =>
              throw StateError('serverFetcher not expected in this test'),
      serverLookupByUuid: serverLookupByUuid,
      currentUser: currentUser,
      resolveServerName: (doctype, uuid) async {
        // Resolve via the in-memory DB's table for this doctype.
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
      writeQueueResolver: writeQueueResolver,
      attachmentBackoff: const [Duration.zero, Duration.zero, Duration.zero],
      networkBackoff: const [Duration.zero, Duration.zero, Duration.zero],
    );
  }

  test(
    'happy path INSERT: sends payload, writes back name + marks synced',
    () async {
      final engine = buildEngine(
        send: (method, payload, serverName) async {
          expect(method, 'POST');
          expect(payload['doctype'], 'Customer');
          expect(payload['customer_name'], 'ACME');
          expect(payload['mobile_uuid'], 'u-c-1');
          return {'name': 'CUST-1', 'modified': '2026-01-01 00:00:00'};
        },
      );
      await engine.runOnce();
      final row = (await db.query('docs__customer')).first;
      expect(row['server_name'], 'CUST-1');
      expect(row['sync_status'], 'synced');
      expect(row['modified'], '2026-01-01 00:00:00');
      // Slim outbox: markDone deletes the row outright. After a successful
      // push the outbox is empty for this uuid.
      final remaining = await db.query(
        'outbox',
        where: 'mobile_uuid = ?',
        whereArgs: ['u-c-1'],
      );
      expect(remaining, isEmpty);
    },
  );

  test('UPDATE: writes back, marks synced', () async {
    await db.update(
      'docs__customer',
      {'server_name': 'CUST-1', 'modified': '2026-01-01'},
      where: 'mobile_uuid=?',
      whereArgs: ['u-c-1'],
    );
    // server_name lives on docs__ now; outbox just records the operation.
    await db.update(
      'outbox',
      {'operation': 'UPDATE'},
      where: 'mobile_uuid=?',
      whereArgs: ['u-c-1'],
    );
    final engine = buildEngine(
      send: (method, payload, serverName) async {
        expect(method, 'PUT');
        expect(serverName, 'CUST-1');
        expect(
          payload['modified'],
          '2026-01-01',
          reason: 'check_if_latest needs the local snapshot modified',
        );
        return {'name': 'CUST-1', 'modified': '2026-01-15 10:00:00'};
      },
    );
    await engine.runOnce();
    final row = (await db.query('docs__customer')).first;
    expect(row['modified'], '2026-01-15 10:00:00');
    expect(row['sync_status'], 'synced');
  });

  test('NetworkError → retries up to N then markFailed(NETWORK)', () async {
    // Default test meta uses autoname=field:mobile_uuid → L1 path. L3's
    // pre-retry GET is gated on preRetryGetCheck, so it must NOT fire here
    // and the attempt count is purely the send retry count.
    var attempts = 0;
    final engine = buildEngine(
      send: (m, p, sn) async {
        attempts++;
        throw NetworkError(message: 'offline');
      },
    );
    await engine.runOnce();
    final row = await outbox.findById(1);
    expect(row!.state, OutboxState.failed);
    expect(row.errorCode, ErrorCode.NETWORK);
    expect(
      attempts,
      greaterThanOrEqualTo(2),
      reason: 'must retry at least once before giving up',
    );
  });

  test('SDK_IN_DRAIN_RETRY_CAP: a timing-out INSERT is sent exactly 1 + 3 '
      'times per drain (SPEC-0030 E3)', () async {
    var sends = 0;
    final engine = buildEngine(
      send: (m, p, sn) async {
        sends++;
        throw TimeoutError(message: 'too slow');
      },
    );
    await engine.runOnce();
    expect(sends, 4);
  });

  test('SDK retry defaults: 2/5/10 s in-drain, 5 across drains (SPEC-0030 E3)',
      () {
    final engine = PushEngine(
      db: db,
      outboxDao: outbox,
      attachmentDao: PendingAttachmentDao(db),
      metaDao: metaDao,
      pool: ConcurrencyPool(maxConcurrent: 1),
      notifier: SyncStateNotifier(),
      idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
      metaResolver: (dt) async => DocTypeMeta(name: dt, fields: const []),
      childMetaResolver: (dt) async => DocTypeMeta(name: dt, fields: const []),
      send: (m, p, sn) async => const {},
      serverFetcher: (_, _) async => const {},
      resolveServerName: (_, _) async => null,
      attachmentUploader:
          (file, {doctype, docname, fileName, isPrivate = true}) =>
              throw UnimplementedError(),
    );
    expect(engine.networkBackoff, const [
      Duration(seconds: 2),
      Duration(seconds: 5),
      Duration(seconds: 10),
    ]);
    expect(engine.maxAutoRetryAttempts, 5);
  });

  test('TimeoutError surfaces with TIMEOUT errorCode', () async {
    final engine = buildEngine(
      send: (m, p, sn) async => throw TimeoutError(message: 'too slow'),
    );
    await engine.runOnce();
    final row = await outbox.findById(1);
    expect(row!.errorCode, ErrorCode.TIMEOUT);
  });

  test(
    'BlockedByUpstream from UuidRewriter (unresolved Link) → markBlocked',
    () async {
      // Add an unresolved local Link to a non-existent target.
      await db.execute('ALTER TABLE docs__customer ADD COLUMN territory TEXT');
      await db.execute(
        'ALTER TABLE docs__customer ADD COLUMN territory__is_local INTEGER',
      );
      await db.update(
        'docs__customer',
        {'territory': 'u-tgt-not-yet', 'territory__is_local': 1},
        where: 'mobile_uuid=?',
        whereArgs: ['u-c-1'],
      );

      var sendCalled = false;
      final engine = buildEngine(
        customMeta: DocTypeMeta(
          name: 'Customer',
          autoname: 'field:mobile_uuid',
          fields: [
            f('customer_name', 'Data'),
            f('territory', 'Link', options: 'Territory'),
          ],
        ),
        send: (m, p, sn) async {
          sendCalled = true;
          return {'name': 'X', 'modified': '2026'};
        },
      );
      await engine.runOnce();
      expect(
        sendCalled,
        isFalse,
        reason: 'send must NOT be called when payload assembly blocks',
      );
      final row = await outbox.findById(1);
      expect(row!.state, OutboxState.blocked);
    },
  );

  test('ServerRejection → markFailed with mapped errorCode', () async {
    final engine = buildEngine(
      send: (m, p, sn) async => throw ServerRejection(
        status: 417,
        rawBody: '{"exc_type":"MandatoryError"}',
      ),
    );
    await engine.runOnce();
    final row = await outbox.findById(1);
    expect(row!.state, OutboxState.failed);
    expect(row.errorCode, ErrorCode.MANDATORY);
  });

  test('LinkExistsError on DELETE → markFailed with structured JSON', () async {
    await db.update(
      'docs__customer',
      {'server_name': 'CUST-1'},
      where: 'mobile_uuid=?',
      whereArgs: ['u-c-1'],
    );
    // server_name lives on docs__; outbox only carries the operation.
    await db.update(
      'outbox',
      {'operation': 'DELETE'},
      where: 'mobile_uuid=?',
      whereArgs: ['u-c-1'],
    );
    final engine = buildEngine(
      send: (m, p, sn) async => throw LinkExistsError(
        linked: {
          'Sales Invoice': ['INV-1', 'INV-2'],
        },
      ),
    );
    await engine.runOnce();
    final row = await outbox.findById(1);
    expect(row!.state, OutboxState.failed);
    expect(row.errorCode, ErrorCode.LINK_EXISTS);
    expect(row.errorMessage, contains('INV-1'));
  });

  test('blocked rows are NOT dispatched', () async {
    await db.update(
      'outbox',
      {'state': 'blocked'},
      where: 'id=?',
      whereArgs: [1],
    );
    var called = false;
    final engine = buildEngine(
      send: (m, p, sn) async {
        called = true;
        return {'name': 'X', 'modified': '2026'};
      },
    );
    await engine.runOnce();
    expect(called, isFalse);
  });

  test('TimestampMismatch → auto-merge + retry once → succeeds', () async {
    // Slim outbox: server_name + push_base_payload live on docs__.
    // The outbox row only carries operation/state/created_at.
    await db.update(
      'docs__customer',
      {
        'server_name': 'CUST-1',
        'modified': '2026-01-01',
        'customer_name': 'LocalEdit',
        // Base snapshot: customer_name was 'ACME' when the user started
        // editing — captured by OfflineRepository.saveDocument and
        // consumed by PushEngine._autoMergeAndRetry.
        'push_base_payload': '{"customer_name":"ACME"}',
      },
      where: 'mobile_uuid=?',
      whereArgs: ['u-c-1'],
    );
    await db.update(
      'outbox',
      {'operation': 'UPDATE'},
      where: 'mobile_uuid=?',
      whereArgs: ['u-c-1'],
    );

    var sendCalls = 0;
    var fetchCalls = 0;
    final engine = buildEngine(
      send: (m, p, sn) async {
        sendCalls++;
        if (sendCalls == 1) {
          throw TimestampMismatchError(serverModified: '2026-01-02');
        }
        // After auto-merge, the second call sends the merged payload.
        // Local edit "LocalEdit" must have survived the merge (ours
        // diverged from base 'ACME'). Server change to 'description'
        // would also be present if we modeled it.
        expect(p['customer_name'], 'LocalEdit');
        return {'name': 'CUST-1', 'modified': '2026-01-03'};
      },
      serverFetcher: (doctype, name) async {
        fetchCalls++;
        // Server's current version: name unchanged since base, modified
        // advanced.
        return {
          'name': 'CUST-1',
          'modified': '2026-01-02',
          'customer_name': 'ACME',
        };
      },
    );
    await engine.runOnce();
    expect(sendCalls, 2, reason: 'one initial + one retry after merge');
    expect(fetchCalls, 1, reason: 'serverFetcher called once for refetch');
    // Slim outbox: markDone deletes the row outright.
    expect(await outbox.findById(1), isNull);
  });

  test(
    'SDK_TIMESTAMP_OWN_WRITE_SYNCED (v1.7): a lost PUT reply whose write landed '
    'is written back as synced, not a conflict',
    () async {
      await db.update(
        'docs__customer',
        {
          'server_name': 'CUST-1',
          'modified': '2026-01-01',
          'customer_name': 'LocalEdit',
          'push_base_payload': null,
        },
        where: 'mobile_uuid=?',
        whereArgs: ['u-c-1'],
      );
      await db.update(
        'outbox',
        {'operation': 'UPDATE'},
        where: 'mobile_uuid=?',
        whereArgs: ['u-c-1'],
      );
      var sendCalls = 0;
      final engine = buildEngine(
        send: (m, p, sn) async {
          sendCalls++;
          throw TimestampMismatchError(serverModified: '2026-01-02');
        },
        serverFetcher: (doctype, name) async => {
          'name': 'CUST-1',
          'modified': '2026-01-02',
          'customer_name': 'LocalEdit',
        },
      );
      await engine.runOnce();
      expect(sendCalls, 1, reason: 'no second PUT: the server already has it');
      expect(await outbox.findById(1), isNull, reason: 'outbox row done');
      final doc = (await db.query('docs__customer',
              where: 'mobile_uuid=?', whereArgs: ['u-c-1']))
          .single;
      expect(doc['sync_status'], 'synced');
      expect(doc['modified'], '2026-01-02');
    },
  );

  group('v1.7 QA r2 on RC: server-filled empties', () {
    final meta = DocTypeMeta(
      name: 'Customer',
      autoname: 'field:mobile_uuid',
      fields: [
        f('customer_name', 'Data'),
        f('father_name', 'Data'),
        f('age', 'Int'),
      ],
    );
    Future<void> seed() async {
      await db.execute('ALTER TABLE docs__customer ADD COLUMN father_name TEXT');
      await db.execute('ALTER TABLE docs__customer ADD COLUMN age INTEGER');
      await db.update(
        'docs__customer',
        {'server_name': 'CUST-1', 'modified': '2026-01-01',
         'customer_name': 'LocalEdit', 'father_name': null, 'age': null,
         'push_base_payload': null},
        where: 'mobile_uuid=?',
        whereArgs: ['u-c-1'],
      );
      await db.update('outbox', {'operation': 'UPDATE'},
          where: 'mobile_uuid=?', whereArgs: ['u-c-1']);
    }

    Map<String, dynamic> server(String modifiedBy) => {
      'name': 'CUST-1',
      'modified': '2026-01-02',
      'modified_by': modifiedBy,
      'customer_name': 'LocalEdit',
      'father_name': 'Filled by the server from the Member',
      'age': 36,
    };

    test('SDK_TIMESTAMP_SERVER_FILLED_EMPTIES_SYNCED: our write landed and the '
        'server filled fields we left empty -> synced', () async {
      await seed();
      final engine = buildEngine(
        customMeta: meta,
        currentUser: () => 'surveyor@x',
        send: (m, p, sn) async =>
            throw TimestampMismatchError(serverModified: '2026-01-02'),
        serverFetcher: (_, _) async => server('surveyor@x'),
      );
      await engine.runOnce();
      expect(await outbox.findById(1), isNull);
      final doc = (await db.query('docs__customer',
              where: 'mobile_uuid=?', whereArgs: ['u-c-1']))
          .single;
      expect(doc['sync_status'], 'synced');
      expect(doc['modified'], '2026-01-02');
    });

    test('SDK_TIMESTAMP_BASE_CLEAR_NOT_LANDED (ca, eb3dda8): with a base, a '
        'field the user cleared since the base is compared, so a same-user '
        'server write at the base values is NOT landed and the clear is re-sent',
        () async {
      await seed();
      await db.update(
        'docs__customer',
        {
          'push_base_payload': jsonEncode({
            'customer_name': 'LocalEdit',
            'father_name': 'Old',
            'age': 1,
          }),
        },
        where: 'mobile_uuid=?',
        whereArgs: ['u-c-1'],
      );
      final payloads = <Map<String, dynamic>>[];
      final engine = buildEngine(
        customMeta: meta,
        currentUser: () => 'surveyor@x',
        send: (m, p, sn) async {
          payloads.add(Map<String, dynamic>.from(p));
          if (payloads.length == 1) {
            throw TimestampMismatchError(serverModified: '2026-01-02');
          }
          return {'name': 'CUST-1', 'modified': '2026-01-03'};
        },
        serverFetcher: (_, _) async => {
          'name': 'CUST-1',
          'modified': '2026-01-02',
          'modified_by': 'surveyor@x',
          'customer_name': 'LocalEdit',
          'father_name': 'Old',
          'age': 1,
        },
      );
      await engine.runOnce();
      expect(payloads.length, 2, reason: 'merged and re-sent, not judged landed');
      expect(payloads.last['father_name'], isNull, reason: 'the clear is sent');
      expect(payloads.last['age'] ?? 0, 0, reason: 'the untick is sent');
    });

    test('SDK_TIMESTAMP_OTHER_WRITER_CONFLICTS: someone else wrote last -> '
        'still a conflict, never silently synced', () async {
      await seed();
      final engine = buildEngine(
        customMeta: meta,
        currentUser: () => 'surveyor@x',
        send: (m, p, sn) async =>
            throw TimestampMismatchError(serverModified: '2026-01-02'),
        serverFetcher: (_, _) async => server('manager@x'),
      );
      await engine.runOnce();
      expect((await outbox.findById(1))!.state, OutboxState.conflict);
    });
  });

  test(
    'SDK_TIMESTAMP_REFETCH_FAILURE_IS_TRANSIENT (v1.7 review): a failed refetch '
    'after a 417 leaves the row failed (NETWORK) and the drain goes on',
    () async {
      await db.update(
        'docs__customer',
        {'server_name': 'CUST-1', 'modified': '2026-01-01',
         'customer_name': 'LocalEdit', 'push_base_payload': null},
        where: 'mobile_uuid=?',
        whereArgs: ['u-c-1'],
      );
      await db.update('outbox', {'operation': 'UPDATE'},
          where: 'mobile_uuid=?', whereArgs: ['u-c-1']);
      await db.insert('docs__customer', {
        'mobile_uuid': 'u-c-2',
        'sync_status': 'dirty',
        'local_modified': 1,
        'customer_name': 'Sibling',
      });
      await outbox.insertPending(
        doctype: 'Customer',
        mobileUuid: 'u-c-2',
        operation: OutboxOperation.insert,
      );
      final engine = buildEngine(
        send: (m, p, sn) async {
          if (p['mobile_uuid'] == 'u-c-1' || sn == 'CUST-1') {
            throw TimestampMismatchError(serverModified: '2026-01-02');
          }
          return {'name': 'CUST-2', 'modified': '2026-01-03'};
        },
        serverFetcher: (doctype, name) async =>
            throw NetworkError(message: 'flaky GET'),
      );
      await engine.runOnce(); // must not throw
      final row = await outbox.findById(1);
      expect(row!.state, OutboxState.failed);
      expect(row.errorCode, ErrorCode.NETWORK);
      final sibling = (await db.query('docs__customer',
              where: 'mobile_uuid=?', whereArgs: ['u-c-2']))
          .single;
      expect(sibling['server_name'], 'CUST-2', reason: 'the drain went on');
    },
  );

  test(
    'TimestampMismatch with empty push_base_payload → markConflict (no auto-merge)',
    () async {
      // Regression for PR#36 review item #6 (claim 2). With an empty
      // base, three-way merge can't tell a "user-left-null" field from
      // a "user-explicitly-cleared" one, and would silently take server
      // values. Safer: surface to the user as conflict.
      await db.update(
        'docs__customer',
        {
          'server_name': 'CUST-1',
          'modified': '2026-01-01',
          'customer_name': 'LocalEdit',
          // push_base_payload deliberately NULL to simulate a legacy or
          // unmetafied save.
          'push_base_payload': null,
        },
        where: 'mobile_uuid=?',
        whereArgs: ['u-c-1'],
      );
      await db.update(
        'outbox',
        {'operation': 'UPDATE'},
        where: 'mobile_uuid=?',
        whereArgs: ['u-c-1'],
      );

      var sendCalls = 0;
      var fetchCalls = 0;
      final engine = buildEngine(
        send: (m, p, sn) async {
          sendCalls++;
          throw TimestampMismatchError(serverModified: '2026-01-02');
        },
        serverFetcher: (doctype, name) async {
          fetchCalls++;
          return {
            'name': 'CUST-1',
            'modified': '2026-01-02',
            'customer_name': 'ServerEdit',
          };
        },
      );
      await engine.runOnce();
      expect(sendCalls, 1, reason: 'no auto-merge attempt with empty base');
      expect(fetchCalls, 1,
          reason: 'v1.7: one refetch to see whether our write already landed; '
              'the server differs, so it stays a conflict');
      final row = await outbox.findById(1);
      expect(row!.state, OutboxState.conflict);
      expect(row.errorCode, ErrorCode.TIMESTAMP_MISMATCH);
    },
  );

  test(
    'TimestampMismatch persists across merge retry → markConflict (no unbounded recursion)',
    () async {
      // Regression for PR#36 review item #2. The merge-retry guard must
      // give up after one attempt and mark the row conflict; if the guard
      // is wrong, the engine recurses forever.
      await db.update(
        'docs__customer',
        {
          'server_name': 'CUST-1',
          'modified': '2026-01-01',
          'customer_name': 'LocalEdit',
          'push_base_payload': '{"customer_name":"ACME"}',
        },
        where: 'mobile_uuid=?',
        whereArgs: ['u-c-1'],
      );
      await db.update(
        'outbox',
        {'operation': 'UPDATE'},
        where: 'mobile_uuid=?',
        whereArgs: ['u-c-1'],
      );

      var sendCalls = 0;
      final engine = buildEngine(
        send: (m, p, sn) async {
          sendCalls++;
          // Server keeps rejecting on every attempt.
          throw TimestampMismatchError(serverModified: '2026-01-0$sendCalls');
        },
        serverFetcher: (doctype, name) async {
          // Server keeps moving each time we refetch.
          return {
            'name': 'CUST-1',
            'modified': '2026-01-0$sendCalls',
            'customer_name': 'ServerEdit',
          };
        },
      );
      await engine.runOnce().timeout(const Duration(seconds: 5));
      // Engine must NOT recurse forever — at most two send attempts
      // (the original + one merge retry).
      expect(
        sendCalls,
        lessThanOrEqualTo(2),
        reason: 'merge guard must stop after one retry, not recurse',
      );
      final row = await outbox.findById(1);
      expect(row, isNotNull);
      expect(row!.state, OutboxState.conflict);
      expect(row.errorCode, ErrorCode.TIMESTAMP_MISMATCH);
    },
  );

  test(
    'L1 INSERT: DuplicateEntryError → fetch by mobile_uuid + write-back',
    () async {
      // Default test setup: autoname=field:mobile_uuid → L1.
      var sendCalls = 0;
      var fetchCalls = 0;
      String? fetchedName;
      final engine = buildEngine(
        send: (m, p, sn) async {
          sendCalls++;
          throw DuplicateEntryError();
        },
        serverFetcher: (doctype, name) async {
          fetchCalls++;
          fetchedName = name;
          return {
            'name': 'u-c-1',
            'modified': '2026-01-02 00:00:00',
            'customer_name': 'ACME',
          };
        },
      );
      await engine.runOnce();
      expect(sendCalls, 1);
      expect(fetchCalls, 1, reason: 'L1 fetches existing doc by mobile_uuid');
      expect(fetchedName, 'u-c-1');
      // Slim outbox: markDone deletes the row outright.
      expect(await outbox.findById(1), isNull);
      final docRow = (await db.query('docs__customer')).first;
      expect(docRow['server_name'], 'u-c-1');
      expect(docRow['sync_status'], 'synced');
    },
  );

  test(
    'L2 INSERT: DuplicateEntryError(existingName) → fetch by name + write-back',
    () async {
      var fetchCalls = 0;
      String? fetchedName;
      final engine = buildEngine(
        // L2: server has dedup hook, no autoname.
        idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: true),
        customMeta: DocTypeMeta(
          name: 'Customer',
          autoname: null,
          fields: [f('customer_name', 'Data')],
        ),
        send: (m, p, sn) async =>
            throw DuplicateEntryError(existingName: 'CUST-existing-7'),
        serverFetcher: (doctype, name) async {
          fetchCalls++;
          fetchedName = name;
          return {'name': 'CUST-existing-7', 'modified': '2026-01-02 00:00:00'};
        },
      );
      await engine.runOnce();
      expect(fetchCalls, 1);
      expect(fetchedName, 'CUST-existing-7');
      // Slim outbox: markDone deletes the row outright.
      expect(await outbox.findById(1), isNull);
      final docRow = (await db.query('docs__customer')).first;
      expect(docRow['server_name'], 'CUST-existing-7');
    },
  );

  test(
    'L3 INSERT: pre-retry GET finds existing → adopt, no second send',
    () async {
      var sendCalls = 0;
      var lookupCalls = 0;
      String? lookupUuid;
      final engine = buildEngine(
        // L3: stock Frappe — no dedup hook, no autoname.
        idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
        customMeta: DocTypeMeta(
          name: 'Customer',
          autoname: null,
          fields: [f('customer_name', 'Data')],
        ),
        send: (m, p, sn) async {
          sendCalls++;
          // First attempt fails network-class — server may or may not
          // have committed. The pre-retry GET below resolves the ambiguity.
          throw NetworkError(message: 'flaky');
        },
        serverLookupByUuid: (doctype, uuid) async {
          lookupCalls++;
          lookupUuid = uuid;
          return {
            'name': 'CUST-was-committed',
            'modified': '2026-01-02 00:00:00',
          };
        },
      );
      await engine.runOnce();
      expect(sendCalls, 1, reason: 'GET found row → no retry POST');
      expect(lookupCalls, 1);
      expect(lookupUuid, 'u-c-1');
      // Slim outbox: markDone deletes the row outright.
      expect(await outbox.findById(1), isNull);
      final docRow = (await db.query('docs__customer')).first;
      expect(docRow['server_name'], 'CUST-was-committed');
    },
  );

  test('L3 INSERT: pre-retry GET finds nothing → continues retrying', () async {
    var sendCalls = 0;
    var lookupCalls = 0;
    final engine = buildEngine(
      idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
      customMeta: DocTypeMeta(
        name: 'Customer',
        autoname: null,
        fields: [f('customer_name', 'Data')],
      ),
      send: (m, p, sn) async {
        sendCalls++;
        throw NetworkError(message: 'flaky');
      },
      serverLookupByUuid: (doctype, uuid) async {
        lookupCalls++;
        return null; // server has nothing — original POSTs really failed
      },
    );
    await engine.runOnce();
    // 4 send attempts (1 initial + 3 retries given networkBackoff length 3).
    // Lookup runs once before each retry → 3 lookups.
    expect(sendCalls, 4);
    expect(lookupCalls, 3);
    final outRow = await outbox.findById(1);
    expect(outRow!.state, OutboxState.failed);
    expect(outRow.errorCode, ErrorCode.NETWORK);
  });

  // ── SPEC-0030 E1 / E2 ────────────────────────────────────────────────────
  // The field SDK re-POSTed an INSERT after a timeout without asking the
  // server whether the first POST had committed (767 duplicate Scheme
  // Applications on prod). These pin the check before every repeat POST.
  final l3Meta = DocTypeMeta(
    name: 'Customer',
    autoname: null,
    fields: [f('customer_name', 'Data')],
  );

  test(
    'SDK_CROSS_DRAIN_INSERT_CHECKS_FIRST: a re-queued INSERT looks up before '
    'its first POST of the drain and adopts the committed row',
    () async {
      // A previous drain dispatched this row (sync_attempts=1) and never got
      // a reply, so it has no server_name.
      await db.update(
        'docs__customer',
        {'sync_attempts': 1},
        where: 'mobile_uuid=?',
        whereArgs: ['u-c-1'],
      );
      var sendCalls = 0;
      var lookupCalls = 0;
      final engine = buildEngine(
        idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
        customMeta: l3Meta,
        send: (m, p, sn) async {
          sendCalls++;
          return {'name': 'CUST-dup', 'modified': '2026-01-03 00:00:00'};
        },
        serverLookupByUuid: (doctype, uuid) async {
          lookupCalls++;
          return {'name': 'CUST-late', 'modified': '2026-01-02 00:00:00'};
        },
      );
      await engine.runOnce();
      expect(lookupCalls, 1);
      expect(sendCalls, 0, reason: 'the first POST committed — never repeat it');
      expect(await outbox.findById(1), isNull);
      final docRow = (await db.query('docs__customer')).first;
      expect(docRow['server_name'], 'CUST-late');
      expect(docRow['sync_status'], 'synced');
    },
  );

  test(
    'SDK_FIRST_EVER_INSERT_NO_LOOKUP: a never-attempted INSERT POSTs directly',
    () async {
      var lookupCalls = 0;
      final engine = buildEngine(
        idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
        customMeta: l3Meta,
        send: (m, p, sn) async => {
          'name': 'CUST-1',
          'modified': '2026-01-01 00:00:00',
        },
        serverLookupByUuid: (doctype, uuid) async {
          lookupCalls++;
          return null;
        },
      );
      await engine.runOnce();
      expect(lookupCalls, 0);
      expect((await db.query('docs__customer')).first['server_name'], 'CUST-1');
    },
  );

  test(
    'SDK_LOOKUP_NETWORK_FAILURE_SKIPS_POST: a lookup that cannot reach the '
    'server sends no POST and keeps backing off',
    () async {
      var sendCalls = 0;
      var lookupCalls = 0;
      final engine = buildEngine(
        idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
        customMeta: l3Meta,
        send: (m, p, sn) async {
          sendCalls++;
          throw TimeoutError(message: 'timed out after 30 s');
        },
        serverLookupByUuid: (doctype, uuid) async {
          lookupCalls++;
          throw NetworkError(message: 'offline');
        },
      );
      await engine.runOnce();
      expect(sendCalls, 1, reason: 'only the original POST; no blind repeat');
      expect(lookupCalls, 3, reason: 'one lookup per remaining attempt');
      final outRow = await outbox.findById(1);
      expect(outRow!.state, OutboxState.failed);
      expect(
        outRow.errorCode == ErrorCode.NETWORK ||
            outRow.errorCode == ErrorCode.TIMEOUT,
        isTrue,
        reason: 'stays in the transient budget',
      );
    },
  );

  test(
    'SDK_DUPLICATE_LINKS_TO_EXISTING: a UniqueValidationError on mobile_uuid '
    'from the server links to the row it already holds',
    () async {
      var lookupCalls = 0;
      final engine = buildEngine(
        idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
        customMeta: l3Meta,
        send: (m, p, sn) async => throw ValidationException(
          'Mobile UUID must be unique',
          {
            'exc_type': 'UniqueValidationError',
            'exception':
                "frappe.exceptions.UniqueValidationError: ('Customer', "
                "'CUST-9', IntegrityError(1062, \"Duplicate entry 'u-c-1' "
                "for key 'mobile_uuid'\"))",
          },
        ),
        serverLookupByUuid: (doctype, uuid) async {
          lookupCalls++;
          return {'name': 'CUST-held', 'modified': '2026-01-02 00:00:00'};
        },
      );
      await engine.runOnce();
      expect(lookupCalls, 1);
      expect(await outbox.findById(1), isNull);
      final docRow = (await db.query('docs__customer')).first;
      expect(docRow['server_name'], 'CUST-held');
      expect(docRow['sync_status'], 'synced');
    },
  );

  test(
    'SDK_UNRESOLVED_DUPLICATE_FAILS_VALIDATION: a mobile_uuid duplicate with '
    'no existing row found → failed/VALIDATION, outside the auto-retry budget',
    () async {
      final engine = buildEngine(
        idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
        customMeta: l3Meta,
        send: (m, p, sn) async =>
            throw DuplicateEntryError(namesMobileUuid: true),
        serverLookupByUuid: (doctype, uuid) async => null,
      );
      await engine.runOnce();
      final outRow = await outbox.findById(1);
      expect(outRow!.state, OutboxState.failed);
      expect(outRow.errorCode, ErrorCode.VALIDATION);
    },
  );

  test(
    'SDK_NAME_CLASH_STAYS_TRANSIENT (v1.1 M3): a 409 naming-series clash '
    'committed nothing, so it stays UNKNOWN and is auto-retried',
    () async {
      final engine = buildEngine(
        idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
        customMeta: l3Meta,
        send: (m, p, sn) async => throw ApiException('Duplicate', 409, {
          'exc_type': 'DuplicateEntryError',
          'exception':
              "frappe.exceptions.DuplicateEntryError: ('Customer', "
              "'DA-2026-0042', IntegrityError(1062, \"Duplicate entry "
              "'DA-2026-0042' for key 'PRIMARY'\"))",
        }),
        serverLookupByUuid: (doctype, uuid) async => null,
      );
      await engine.runOnce();
      final outRow = await outbox.findById(1);
      expect(outRow!.state, OutboxState.failed);
      expect(outRow.errorCode, ErrorCode.UNKNOWN);
    },
  );

  test(
    'SDK_LOOKUP_5XX_SKIPS_POST (v1.1 M4): a 502/503/504 on the lookup is '
    '"could not ask", not "not there"',
    () async {
      await db.update(
        'docs__customer',
        {'sync_attempts': 1},
        where: 'mobile_uuid=?',
        whereArgs: ['u-c-1'],
      );
      var sendCalls = 0;
      final engine = buildEngine(
        idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
        customMeta: l3Meta,
        send: (m, p, sn) async {
          sendCalls++;
          return {'name': 'CUST-dup', 'modified': '2026-01-03 00:00:00'};
        },
        serverLookupByUuid: (doctype, uuid) async =>
            throw ApiException('Bad Gateway', 502),
      );
      await engine.runOnce();
      expect(sendCalls, 0, reason: 'no blind POST behind a gateway error');
      final outRow = await outbox.findById(1);
      expect(outRow!.state, OutboxState.failed);
      expect(outRow.errorCode, ErrorCode.NETWORK);
      // v1.2 low: a permanent 5xx is bounded by the across-drain cap of 5
      // (resetTransientFailedToPending), after which the row stays failed
      // with this reason on it.
      expect(outRow.errorMessage, contains('502'));
    },
  );

  // ── SPEC-0030 v1.1 H1: push-side adoption meets a pulled row ────────────
  test(
    'SDK_ADOPT_THEN_PULL: the push adopts the ghost commit first, then the '
    'pull of the same row updates it — still one row',
    () async {
      await db.update(
        'docs__customer',
        {'sync_attempts': 1},
        where: 'mobile_uuid=?',
        whereArgs: ['u-c-1'],
      );
      final engine = buildEngine(
        idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
        customMeta: l3Meta,
        send: (m, p, sn) async => throw StateError('must not POST'),
        serverLookupByUuid: (doctype, uuid) async => {
          'name': 'CUST-G',
          'modified': '2026-01-02 00:00:00',
        },
      );
      await engine.runOnce();
      await PullApply.applyPage(
        db: db,
        parentMeta: l3Meta,
        parentTable: 'docs__customer',
        childMetasByFieldname: const {},
        rows: [
          {
            'name': 'CUST-G',
            'modified': '2026-01-03 00:00:00',
            'mobile_uuid': 'u-c-1',
            'customer_name': 'ACME',
          },
        ],
      );
      final rows = await db.query('docs__customer');
      expect(rows, hasLength(1));
      expect(rows.single['server_name'], 'CUST-G');
      expect(rows.single['modified'], '2026-01-03 00:00:00');
      expect(await db.query('outbox'), isEmpty);
    },
  );

  test(
    'SDK_ADOPT_MERGES_CLEAN_PULLED_COPY: a clean pulled row already holding '
    'the server_name is folded into the local record, no index clash',
    () async {
      // A field device's older pull minted a v4 for the ghost commit.
      await db.insert('docs__customer', {
        'mobile_uuid': 'pulled-v4',
        'server_name': 'CUST-G',
        'sync_status': 'synced',
        'local_modified': 1,
        'customer_name': 'ACME',
      });
      final engine = buildEngine(
        idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
        customMeta: l3Meta,
        send: (m, p, sn) async => {
          'name': 'CUST-G',
          'modified': '2026-01-02 00:00:00',
        },
      );
      await engine.runOnce();
      final rows = await db.query('docs__customer');
      expect(rows, hasLength(1));
      expect(rows.single['mobile_uuid'], 'u-c-1');
      expect(rows.single['server_name'], 'CUST-G');
      expect(rows.single['sync_status'], 'synced');
      expect(await db.query('outbox'), isEmpty);
    },
  );

  test(
    'SDK_FOLD_KEEPS_REFERENCED_COPY (v1.2 H): a clean pulled copy that a '
    'follow-up links to by uuid is kept, so the follow-up stays syncable',
    () async {
      await db.insert('docs__customer', {
        'mobile_uuid': 'pulled-v4',
        'server_name': 'CUST-G',
        'sync_status': 'synced',
        'local_modified': 1,
        'customer_name': 'ACME',
      });
      // A follow-up of another doctype, created against the pulled copy.
      await db.execute(
        'CREATE TABLE docs__visit (mobile_uuid TEXT PRIMARY KEY, '
        'server_name TEXT, customer TEXT, customer__is_local INTEGER)',
      );
      await db.insert('docs__visit', {
        'mobile_uuid': 'visit-1',
        'customer': 'pulled-v4',
        'customer__is_local': 1,
      });
      final engine = buildEngine(
        idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
        customMeta: l3Meta,
        send: (m, p, sn) async => {
          'name': 'CUST-G',
          'modified': '2026-01-02 00:00:00',
        },
      );
      await engine.runOnce();
      final copy = await db.query(
        'docs__customer',
        where: 'mobile_uuid = ?',
        whereArgs: ['pulled-v4'],
      );
      expect(copy.single['server_name'], 'CUST-G',
          reason: 'the follow-up link still resolves to a server name');
      final outRow = await outbox.findById(1);
      expect(outRow!.state, OutboxState.conflict);
      expect(outRow.errorMessage, contains('CUST-G'));
    },
  );

  test(
    'SDK_FOLD_SEES_UUID_INSIDE_JSON (v1.4): a uuid embedded in JSON text '
    '(push_base_payload, a Table MultiSelect value) counts as a reference',
    () async {
      await db.insert('docs__customer', {
        'mobile_uuid': 'pulled-v4',
        'server_name': 'CUST-G',
        'sync_status': 'synced',
        'local_modified': 1,
        'customer_name': 'ACME',
      });
      await db.execute(
        'CREATE TABLE docs__visit (mobile_uuid TEXT PRIMARY KEY, '
        'server_name TEXT, push_base_payload TEXT)',
      );
      await db.insert('docs__visit', {
        'mobile_uuid': 'visit-1',
        'push_base_payload': '{"customer":"pulled-v4","n":1}',
      });
      final engine = buildEngine(
        idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
        customMeta: l3Meta,
        send: (m, p, sn) async => {
          'name': 'CUST-G',
          'modified': '2026-01-02 00:00:00',
        },
      );
      await engine.runOnce();
      expect(
        await db.query('docs__customer',
            where: 'mobile_uuid = ?', whereArgs: ['pulled-v4']),
        hasLength(1),
      );
      expect((await outbox.findById(1))!.state, OutboxState.conflict);
    },
  );

  test(
    'SDK_L1_DUPLICATE_UNFETCHABLE_IS_FINAL (v1.2 low): on a field-named '
    'doctype the clash IS the uuid; a refused fetch fails VALIDATION',
    () async {
      final engine = buildEngine(
        send: (m, p, sn) async => throw ApiException('Duplicate', 409, {
          'exc_type': 'DuplicateEntryError',
        }),
        serverFetcher: (doctype, name) async =>
            throw ApiException('Not found', 404),
      );
      await engine.runOnce();
      final outRow = await outbox.findById(1);
      expect(outRow!.state, OutboxState.failed);
      expect(outRow.errorCode, ErrorCode.VALIDATION);
    },
  );

  for (final c in [
    (
      label: 'a 5xx stays transient',
      error: ApiException('Service Unavailable', 503),
      code: ErrorCode.NETWORK,
    ),
    (
      label: 'a 401 is AUTH',
      error: AuthException('session expired', 401),
      code: ErrorCode.AUTH,
    ),
    (
      label: 'a 403 is AUTH',
      error: AuthException('forbidden', 403),
      code: ErrorCode.AUTH,
    ),
  ]) {
    test('SDK_L1_DUPLICATE_FETCH_FAILURE (v1.3): ${c.label}, not VALIDATION',
        () async {
      final engine = buildEngine(
        send: (m, p, sn) async => throw ApiException('Duplicate', 409, {
          'exc_type': 'DuplicateEntryError',
        }),
        serverFetcher: (doctype, name) async => throw c.error,
      );
      await engine.runOnce();
      final outRow = await outbox.findById(1);
      expect(outRow!.state, OutboxState.failed);
      expect(outRow.errorCode, c.code);
    });
  }

  group('adoptedDiffersFromLocal (SPEC-0030 v1.4)', () {
    test('SDK_ADOPT_CHECK_NULL_IS_ZERO (v1.7): an empty number or Check equals 0', () {
      for (final local in [null, '']) {
        expect(
          adoptedDiffersFromLocal(
            {'application_filled': local, 'age': local},
            {'application_filled': 0, 'age': 0},
            numericFields: const {'application_filled', 'age'},
          ),
          isFalse,
          reason: 'server stores NOT NULL DEFAULT 0; $local and 0 are one value',
        );
      }
      expect(
        adoptedDiffersFromLocal(
          {'application_filled': null},
          {'application_filled': 1},
          numericFields: const {'application_filled'},
        ),
        isTrue,
        reason: 'unticked vs ticked is a real difference',
      );
      expect(
        adoptedDiffersFromLocal({'note': null}, {'note': '0'}),
        isTrue,
        reason: 'a text field keeps text semantics',
      );
    });

    test('type round-trips and bookkeeping are not edits', () {
      expect(
        adoptedDiffersFromLocal(
          {'doctype': 'X', 'a': '', 'n': 1, 'f': 1, 'modified': 'x'},
          {'a': null, 'n': '1', 'f': true, 'modified': 'y', 'name': 'S'},
          numericFields: const {'n', 'f'},
        ),
        isFalse,
      );
    });

    test('v1.6: a text field compares as text — "012" → "12" is an edit', () {
      expect(adoptedDiffersFromLocal({'code': '12'}, {'code': '012'}), isTrue);
      expect(adoptedDiffersFromLocal({'code': '1'}, {'code': '1.0'}), isTrue);
      expect(adoptedDiffersFromLocal({'code': ''}, {'code': null}), isFalse);
    });

    test('v1.6: an Int field compares by value — 1 vs "1" is equal', () {
      expect(
        adoptedDiffersFromLocal(
          {'age': 1},
          {'age': '1'},
          numericFields: const {'age'},
        ),
        isFalse,
      );
    });

    test('v1.6: child numeric fields come from the child meta', () {
      final local = {
        'items': [
          {'qty': 2, 'code': '012'},
        ],
      };
      final server = {
        'items': [
          {'qty': '2.0', 'code': '012'},
        ],
      };
      expect(
        adoptedDiffersFromLocal(
          local,
          server,
          childNumericFields: const {
            'items': {'qty'},
          },
        ),
        isFalse,
      );
      expect(adoptedDiffersFromLocal(local, server), isTrue,
          reason: 'without the meta, qty compares as text');
    });
    test('a changed scalar or child value is an edit', () {
      expect(adoptedDiffersFromLocal({'a': 'v2'}, {'a': 'v1'}), isTrue);
      expect(
        adoptedDiffersFromLocal(
          {
            'items': [
              {'doctype': 'C', 'qty': 2, 'idx': 0},
            ],
          },
          {
            'items': [
              {'name': 'r1', 'qty': 1, 'idx': 1},
            ],
          },
        ),
        isTrue,
      );
      expect(
        adoptedDiffersFromLocal({'items': [{}, {}]}, {'items': [{}]}),
        isTrue,
        reason: 'a row added after the timeout',
      );
    });
    test('a key the server doc lacks is not judged', () {
      expect(adoptedDiffersFromLocal({'a': 'v2'}, {'name': 'S'}), isFalse);
    });
  });

  // ── SPEC-0030 v1.4: an adoption must not swallow a post-timeout edit ────
  // v1 committed with its reply lost; the surveyor then edited (v2 is in the
  // live row, the INSERT outbox row merely re-armed). Adopting the server row
  // as "synced" would mean v2 is never sent.
  Future<void> seedEditedAfterTimeout() async {
    await db.update(
      'docs__customer',
      {'sync_attempts': 1, 'customer_name': 'ACME v2'},
      where: 'mobile_uuid=?',
      whereArgs: ['u-c-1'],
    );
  }

  test(
    'SDK_ADOPT_SENDS_LATER_EDIT (lookup): timeout → edit → adopt via the '
    'lookup → a PUT carrying v2 and the server modified goes out',
    () async {
      await seedEditedAfterTimeout();
      final sent = <(String, String?, Map<String, Object?>)>[];
      final engine = buildEngine(
        idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
        customMeta: l3Meta,
        send: (m, p, sn) async {
          sent.add((m, sn, Map.of(p)));
          if (m == 'POST') throw StateError('must not POST again');
          return {'name': 'CUST-G', 'modified': '2026-01-03 00:00:00'};
        },
        serverLookupByUuid: (doctype, uuid) async => {
          'name': 'CUST-G',
          'modified': '2026-01-02 00:00:00',
          'customer_name': 'ACME v1',
        },
      );
      await engine.runOnce();
      expect(sent, hasLength(1));
      final (method, target, body) = sent.single;
      expect(method, 'PUT');
      expect(target, 'CUST-G');
      expect(body['customer_name'], 'ACME v2');
      expect(body['modified'], '2026-01-02 00:00:00',
          reason: 'check_if_latest against the adopted row');
      final row = (await db.query('docs__customer')).single;
      expect(row['server_name'], 'CUST-G');
      expect(row['customer_name'], 'ACME v2');
      expect(row['sync_status'], 'synced');
      expect(row['modified'], '2026-01-03 00:00:00');
      expect(await db.query('outbox'), isEmpty);
    },
  );

  test(
    'SDK_ADOPT_SENDS_LATER_EDIT (_resolveDuplicate): a duplicate refusal '
    'linked to a server row holding v1 still sends v2',
    () async {
      await db.update(
        'docs__customer',
        {'customer_name': 'ACME v2'},
        where: 'mobile_uuid=?',
        whereArgs: ['u-c-1'],
      );
      final sent = <(String, String?, Map<String, Object?>)>[];
      final engine = buildEngine(
        idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
        customMeta: l3Meta,
        send: (m, p, sn) async {
          sent.add((m, sn, Map.of(p)));
          if (m == 'POST') {
            throw DuplicateEntryError(namesMobileUuid: true);
          }
          return {'name': 'CUST-G', 'modified': '2026-01-03 00:00:00'};
        },
        serverLookupByUuid: (doctype, uuid) async => {
          'name': 'CUST-G',
          'modified': '2026-01-02 00:00:00',
          'customer_name': 'ACME v1',
        },
      );
      await engine.runOnce();
      expect(sent.map((e) => e.$1), ['POST', 'PUT']);
      expect(sent.last.$2, 'CUST-G');
      expect(sent.last.$3['customer_name'], 'ACME v2');
      expect(sent.last.$3['modified'], '2026-01-02 00:00:00');
      final row = (await db.query('docs__customer')).single;
      expect(row['sync_status'], 'synced');
      expect(row['customer_name'], 'ACME v2');
      expect(await db.query('outbox'), isEmpty);
    },
  );

  test(
    'SDK_ADOPT_TEXT_EDIT_012 (v1.6): a Data field edited "012" → "12" after '
    'the timeout is sent as a PUT; an Int 1 vs "1" alone would not be',
    () async {
      await db.update(
        'docs__customer',
        {'sync_attempts': 1, 'customer_name': '12'},
        where: 'mobile_uuid=?',
        whereArgs: ['u-c-1'],
      );
      final sent = <(String, Map<String, Object?>)>[];
      final engine = buildEngine(
        idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
        customMeta: l3Meta,
        send: (m, p, sn) async {
          sent.add((m, Map.of(p)));
          return {'name': 'CUST-G', 'modified': '2026-01-03 00:00:00'};
        },
        serverLookupByUuid: (doctype, uuid) async => {
          'name': 'CUST-G',
          'modified': '2026-01-02 00:00:00',
          'customer_name': '012',
        },
      );
      await engine.runOnce();
      expect(sent.map((e) => e.$1), ['PUT']);
      expect(sent.single.$2['customer_name'], '12');
    },
  );

  test(
    'SDK_ADOPT_EQUAL_NO_PUT: the server already holds the local values → '
    'adopted as synced, nothing sent',
    () async {
      await db.update(
        'docs__customer',
        {'sync_attempts': 1},
        where: 'mobile_uuid=?',
        whereArgs: ['u-c-1'],
      );
      var sends = 0;
      final engine = buildEngine(
        idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
        customMeta: l3Meta,
        send: (m, p, sn) async {
          sends++;
          return const {};
        },
        serverLookupByUuid: (doctype, uuid) async => {
          'name': 'CUST-G',
          'modified': '2026-01-02 00:00:00',
          'customer_name': 'ACME',
          'owner': 'someone@x',
          'docstatus': 0,
        },
      );
      await engine.runOnce();
      expect(sends, 0);
      final row = (await db.query('docs__customer')).single;
      expect(row['server_name'], 'CUST-G');
      expect(row['sync_status'], 'synced');
    },
  );

  test(
    'SDK_ADOPT_PUT_FAILURE_KEEPS_LINK: if the follow-up PUT fails, the row '
    'keeps server_name and its UPDATE stays queued (never a blind POST)',
    () async {
      await seedEditedAfterTimeout();
      final methods = <String>[];
      final engine = buildEngine(
        idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
        customMeta: l3Meta,
        send: (m, p, sn) async {
          methods.add(m);
          throw NetworkError(message: 'offline');
        },
        serverLookupByUuid: (doctype, uuid) async => {
          'name': 'CUST-G',
          'modified': '2026-01-02 00:00:00',
          'customer_name': 'ACME v1',
        },
      );
      await engine.runOnce();
      expect(methods.toSet(), {'PUT'});
      final row = (await db.query('docs__customer')).single;
      expect(row['server_name'], 'CUST-G');
      expect(row['customer_name'], 'ACME v2');
      expect(row['sync_status'], isNot('synced'));
      final ob = (await db.query('outbox')).single;
      expect(ob['operation'], 'UPDATE');
      expect(ob['state'], 'failed');
    },
  );

  test(
    'SDK_ADOPT_DIRTY_PULLED_COPY_CONFLICTS: a pulled copy with its own '
    'unsent edits is never deleted; the INSERT goes to conflict with a reason',
    () async {
      await db.insert('docs__customer', {
        'mobile_uuid': 'pulled-v4',
        'server_name': 'CUST-G',
        'sync_status': 'dirty',
        'local_modified': 1,
        'customer_name': 'ACME edited',
      });
      final engine = buildEngine(
        idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: false),
        customMeta: l3Meta,
        send: (m, p, sn) async => {
          'name': 'CUST-G',
          'modified': '2026-01-02 00:00:00',
        },
      );
      await engine.runOnce();
      expect(await db.query('docs__customer'), hasLength(2));
      final outRow = await outbox.findById(1);
      expect(outRow!.state, OutboxState.conflict);
      expect(outRow.errorMessage, contains('CUST-G'));
    },
  );

  test(
    'WriteQueue: response writeback routes through per-doctype queue',
    () async {
      final resolved = <String>[];
      final queues = <String, WriteQueue>{};
      final engine = buildEngine(
        send: (m, p, sn) async => {
          'name': 'CUST-1',
          'modified': '2026-01-01 00:00:00',
        },
        writeQueueResolver: (doctype) {
          resolved.add(doctype);
          return queues.putIfAbsent(
            doctype,
            () => WriteQueue(db: db, doctype: doctype),
          );
        },
      );
      await engine.runOnce();
      expect(resolved, [
        'Customer',
      ], reason: 'one queue resolved per parent doctype');
      final docRow = (await db.query('docs__customer')).first;
      expect(docRow['server_name'], 'CUST-1');
      expect(docRow['sync_status'], 'synced');
      // Slim outbox: markDone deletes the row outright.
      expect(await outbox.findById(1), isNull);
    },
  );

  test(
    'tier ordering: dependent row dispatches AFTER its dependency',
    () async {
      // Add a second outbox row that depends on the first via a UUID-shaped
      // reference in its payload. Tier 1 (dependent) must dispatch after
      // tier 0 (the original row).
      await db.insert('docs__customer', {
        'mobile_uuid': 'b1c2d3e4-f5a6-4789-89ab-cdef01234567',
        'sync_status': 'dirty',
        'local_modified': 2,
        'customer_name': 'Dependent',
      });
      await outbox.insertPending(
        doctype: 'Customer',
        mobileUuid: 'b1c2d3e4-f5a6-4789-89ab-cdef01234567',
        operation: OutboxOperation.insert,
      );
      // Update the first outbox row to use a v4-shaped uuid so the scanner
      // can match the reference.
      await db.update(
        'docs__customer',
        {'mobile_uuid': 'a1b2c3d4-e5f6-4789-89ab-cdef01234567'},
        where: 'mobile_uuid=?',
        whereArgs: ['u-c-1'],
      );
      await db.update(
        'outbox',
        {'mobile_uuid': 'a1b2c3d4-e5f6-4789-89ab-cdef01234567'},
        where: 'mobile_uuid=?',
        whereArgs: ['u-c-1'],
      );

      final dispatchOrder = <String>[];
      final engine = buildEngine(
        send: (method, payload, serverName) async {
          dispatchOrder.add(payload['mobile_uuid'] as String);
          return {
            'name': 'SRV-${dispatchOrder.length}',
            'modified': '2026-01-0${dispatchOrder.length}',
          };
        },
      );
      await engine.runOnce();
      expect(dispatchOrder, [
        'a1b2c3d4-e5f6-4789-89ab-cdef01234567',
        'b1c2d3e4-f5a6-4789-89ab-cdef01234567',
      ]);
    },
  );
}
