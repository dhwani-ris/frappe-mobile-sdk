import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/api/client.dart';
import 'package:frappe_mobile_sdk/src/concurrency/concurrency_pool.dart';
import 'package:frappe_mobile_sdk/src/database/app_database.dart';
import 'package:frappe_mobile_sdk/src/database/daos/outbox_dao.dart';
import 'package:frappe_mobile_sdk/src/database/daos/pending_attachment_dao.dart';
import 'package:frappe_mobile_sdk/src/models/doc_field.dart';
import 'package:frappe_mobile_sdk/src/models/doc_type_meta.dart';
import 'package:frappe_mobile_sdk/src/models/outbox_row.dart';
import 'package:frappe_mobile_sdk/src/services/local_writer.dart';
import 'package:frappe_mobile_sdk/src/services/offline_repository.dart';
import 'package:frappe_mobile_sdk/src/services/sync_controller.dart';
import 'package:frappe_mobile_sdk/src/services/sync_engine_builder.dart'
    show lookupByMobileUuid;
import 'package:frappe_mobile_sdk/src/sync/idempotency_strategy.dart';
import 'package:frappe_mobile_sdk/src/sync/push_engine.dart';
import 'package:frappe_mobile_sdk/src/sync/push_error.dart';
import 'package:frappe_mobile_sdk/src/sync/sync_state_notifier.dart';
import 'package:frappe_mobile_sdk/src/utils/media_store.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// What must survive a lost reply, an edit made while a push runs, and a delete:
/// the real repository, push engine and pull over an in-memory database.
void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  final visit = DocTypeMeta(
    name: 'Visit',
    fields: [
      DocField(fieldname: 'title', fieldtype: 'Data'),
      DocField(fieldname: 'status', fieldtype: 'Data'),
      DocField(fieldname: 'photo', fieldtype: 'Attach Image'),
      DocField(fieldname: 'photo2', fieldtype: 'Attach Image'),
      DocField(fieldname: 'site', fieldtype: 'Link', options: 'Site'),
      DocField(fieldname: 'items', fieldtype: 'Table', options: 'Visit Item'),
    ],
  );
  final item = DocTypeMeta(
    name: 'Visit Item',
    isTable: true,
    fields: [DocField(fieldname: 'label', fieldtype: 'Data')],
  );
  final site = DocTypeMeta(
    name: 'Site',
    fields: [DocField(fieldname: 'title', fieldtype: 'Data')],
  );
  final metas = {'Visit': visit, 'Visit Item': item, 'Site': site};

  late AppDatabase appDb;
  late Database db;
  late OfflineRepository repo;
  late Directory tmp;
  late _Server server;

  setUp(() async {
    appDb = await AppDatabase.inMemoryDatabase();
    db = appDb.rawDatabase;
    tmp = await Directory.systemTemp.createTemp('review_core');
    MediaStore.overrideRootForTest(tmp.path);
    server = _Server();
    for (final m in metas.values) {
      await db.insert('doctype_meta', {
        'doctype': m.name,
        'metaJson': jsonEncode(m.toJson()),
        'isMobileForm': m.isTable ? 0 : 1,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    repo = OfflineRepository(
      appDb,
      localWriter: LocalWriter(db, (d) async => metas[d]!),
      metaFetcher: (d) async => metas[d]!,
    );
    await repo.ensureSchemaForClosure(
      metas: metas,
      childDoctypes: {'Visit Item'},
    );
  });

  tearDown(() async {
    await appDb.close();
    MediaStore.overrideRootForTest(null);
  });

  PushEngine engine({bool documentsFirst = false}) => PushEngine(
    db: db,
    outboxDao: OutboxDao(db),
    attachmentDao: PendingAttachmentDao(db),
    metaDao: appDb.doctypeMetaDao,
    pool: ConcurrencyPool(maxConcurrent: 2),
    notifier: SyncStateNotifier(),
    idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: true),
    metaResolver: (d) async => metas[d]!,
    childMetaResolver: (d) async => metas[d]!,
    send: server.send,
    serverFetcher: server.fetch,
    serverLookupByUuid: server.lookup,
    resolveServerName: (dt, uuid) async {
      final rows = await db.query(
        'docs__${dt.toLowerCase()}',
        where: 'mobile_uuid = ? AND server_name IS NOT NULL',
        whereArgs: [uuid],
      );
      return rows.isEmpty ? null : rows.first['server_name'] as String;
    },
    attachmentUploader: server.upload,
    sendDocumentsBeforeAttachments: documentsFirst,
    attachmentBackoff: const [Duration.zero],
    networkBackoff: const [Duration.zero],
  );

  String file(String name) =>
      (File('${tmp.path}/$name')..writeAsStringSync(name)).path;

  Future<String> save(Map<String, dynamic> data, {String dt = 'Visit'}) =>
      repo.saveDocument(doctype: dt, data: data);

  Future<Map<String, Object?>> local(String uuid) async => (await db.query(
    'docs__visit',
    where: 'mobile_uuid = ?',
    whereArgs: [uuid],
  )).single;

  Future<List<OutboxRow>> outbox() async => [
    for (final r in await db.query('outbox', orderBy: 'id'))
      OutboxRow.fromMap(r),
  ];

  test(
    'a create without a reply that a pull finds first is no conflict',
    () async {
      server.replyLost = 9;
      final uuid = await save({'title': 'A'});
      await engine().runOnce();
      server.replyLost = 0;
      // The pull that precedes the push in SyncController.syncNow.
      await repo.applyServerPage(
        doctype: 'Visit',
        rows: [
          {...server.docs['V-1']!},
        ],
      );
      await engine().runOnce();
      final rows = await outbox();
      expect(rows.map((r) => '${r.state} ${r.errorMessage}'), isEmpty);
      expect((await local(uuid))['sync_status'], 'synced');
    },
  );

  test('documents first: the photo arrives when the create got no reply and '
      'the document was edited', () async {
    server.replyLost = 9;
    final uuid = await save({'title': 'typo', 'photo': file('a.jpg')});
    await engine(documentsFirst: true).runOnce();
    server.replyLost = 0;
    final row = await local(uuid);
    await save({
      'mobile_uuid': uuid,
      'title': 'corrected',
      'photo': row['photo'],
    });
    await engine(documentsFirst: true).runOnce();
    await engine(documentsFirst: true).runOnce();
    expect(server.docs['V-1']!['title'], 'corrected');
    expect(await outbox(), isEmpty);
    expect((await local(uuid))['sync_status'], 'synced');
    expect(server.docs['V-1']!['photo'], '/files/a.jpg');
  });

  test(
    'an edit made during the first push keeps a value the server set',
    () async {
      server.onInsert = (d) => d['status'] = 'Open';
      final uuid = await save({'title': 'A', 'status': null});
      server.onSend = () async {
        server.onSend = null;
        await save({'mobile_uuid': uuid, 'title': 'B', 'status': null});
      };
      await engine().runOnce();
      await engine().runOnce();
      expect(server.docs['V-1']!['title'], 'B');
      expect(server.docs['V-1']!['status'], 'Open');
    },
  );

  test('an edit made after the first push keeps it too', () async {
    server.onInsert = (d) => d['status'] = 'Open';
    final uuid = await save({'title': 'A', 'status': null});
    await engine().runOnce();
    await save({'mobile_uuid': uuid, 'title': 'B', 'status': null});
    await engine().runOnce();
    expect(server.docs['V-1']!['title'], 'B');
    expect(server.docs['V-1']!['status'], 'Open');
  });

  test(
    'an edit made during the first push keeps rows the server added',
    () async {
      server.onInsert = (d) => d['items'] = [
        {'name': 'srv-1', 'label': 'checklist'},
      ];
      final uuid = await save({'title': 'A', 'items': []});
      server.onSend = () async {
        server.onSend = null;
        await save({'mobile_uuid': uuid, 'title': 'B', 'items': []});
      };
      await engine().runOnce();
      await engine().runOnce();
      expect(server.docs['V-1']!['title'], 'B');
      expect(server.docs['V-1']!['items'], hasLength(1));
    },
  );

  test('documents first: rows added on the server while a photo waited '
      'survive an edit', () async {
    server.uploadFails = true;
    final uuid = await save({
      'title': 'A',
      'photo': file('a.jpg'),
      'items': [],
    });
    await engine(documentsFirst: true).runOnce();
    server.edit('V-1', {
      'items': [
        {'name': 'r1', 'label': 'added in Desk'},
      ],
    });
    final row = await local(uuid);
    await save({
      'mobile_uuid': uuid,
      'title': 'B',
      'photo': row['photo'],
      'items': [],
    });
    await engine(documentsFirst: true).runOnce();
    expect(server.docs['V-1']!['title'], 'B');
    expect(server.docs['V-1']!['items'], hasLength(1));
  });

  test('and without a waiting photo', () async {
    final uuid = await save({'title': 'A', 'items': []});
    await engine(documentsFirst: true).runOnce();
    server.edit('V-1', {
      'items': [
        {'name': 'r1', 'label': 'added in Desk'},
      ],
    });
    await save({'mobile_uuid': uuid, 'title': 'B', 'items': []});
    await engine(documentsFirst: true).runOnce();
    expect(server.docs['V-1']!['title'], 'B');
    expect(server.docs['V-1']!['items'], hasLength(1));
  });

  test('an edit saved while a conflict is being merged is kept', () async {
    final uuid = await save({'title': 'A'});
    await engine().runOnce();
    server.edit('V-1', {'status': 'Approved'});
    await save({'mobile_uuid': uuid, 'title': 'B'});
    server.onFetch = () async {
      server.onFetch = null;
      await save({'mobile_uuid': uuid, 'title': 'C'});
    };
    await engine().runOnce();
    await engine().runOnce();
    expect(server.docs['V-1']!['title'], 'C');
    expect((await local(uuid))['title'], 'C');
  });

  test(
    'an update without a reply, then changed back, reaches the server',
    () async {
      final uuid = await save({'title': 'A'});
      await engine().runOnce();
      server.replyLost = 9;
      await save({'mobile_uuid': uuid, 'title': 'B'});
      // One attempt: the reply is lost and the retry is not answered either.
      server.dropAfterLost = true;
      await engine().runOnce();
      expect(server.docs['V-1']!['title'], 'B');
      server
        ..replyLost = 0
        ..dropAfterLost = false;
      await save({'mobile_uuid': uuid, 'title': 'A'});
      await engine().runOnce();
      expect(await outbox(), isEmpty);
      expect(server.docs['V-1']!['title'], 'A');
    },
  );

  test(
    'a create without a reply, then deleted, is not left on the server',
    () async {
      server.replyLost = 9;
      final uuid = await save({'title': 'A'});
      await engine().runOnce();
      server.replyLost = 0;
      await repo.deleteDocument(doctype: 'Visit', mobileUuid: uuid);
      await engine().runOnce();
      expect(await outbox(), isEmpty);
      expect(server.docs, isEmpty);
    },
  );

  test('a record deleted while its photos upload empties the queue', () async {
    final uuid = await save({
      'title': 'A',
      'photo': file('a.jpg'),
      'photo2': file('b.jpg'),
    });
    server.onUpload = () async {
      server.onUpload = null;
      await repo.deleteDocument(doctype: 'Visit', mobileUuid: uuid);
    };
    for (var i = 0; i < 4; i++) {
      await engine().runOnce();
    }
    expect([
      for (final r in await outbox())
        '${r.operation} ${r.state} ${r.errorCode} ${r.errorMessage}',
    ], isEmpty);
    expect((await repo.unsyncedWork()).documentCount, 0);
  });

  test(
    'a refused edit leaves no row behind once the record is deleted',
    () async {
      final uuid = await save({'title': 'A'});
      await engine().runOnce();
      await save({'mobile_uuid': uuid, 'title': 'bad'});
      server.refusePut = true;
      server.onSend = () async {
        server.onSend = null;
        await repo.deleteDocument(doctype: 'Visit', mobileUuid: uuid);
      };
      await engine().runOnce();
      await engine().runOnce();
      expect(server.docs, isEmpty);
      expect([
        for (final r in await outbox())
          '${r.operation} ${r.state} ${r.errorCode} ${r.errorMessage}',
      ], isEmpty);
    },
  );

  test('creates that wait for a refused record cost no requests', () async {
    server.refuseTitle = 'bad site';
    final siteUuid = await save({'title': 'bad site'}, dt: 'Site');
    for (var i = 0; i < 20; i++) {
      await save({'title': 'v$i', 'site': siteUuid, 'site__is_local': 1});
    }
    await engine().runOnce();
    server.lookups = 0;
    await engine().runOnce();
    expect(server.lookups, 0);
  });

  test('a push asked for while one runs sends what that one could not '
      'reach', () async {
    server.offline = true;
    await save({'title': 'A'});
    final e = engine();
    server.onOffline = () async {
      if (server.sends == 2) {
        // The connection is back and the app asks for a push.
        server.offline = false;
        unawaited(Future<void>.delayed(Duration.zero, e.runOnce));
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    };
    await e.runOnce();
    expect([
      for (final r in await outbox()) '${r.state} ${r.errorCode}',
    ], isEmpty);
  });

  test('a create that arrives late does not swallow the correction', () async {
    // First attempt: nothing comes back, the server still works on it.
    server.offline = true;
    final uuid = await save({'title': 'typo'});
    await engine().runOnce();
    await save({'mobile_uuid': uuid, 'title': 'corrected'});
    // Second attempt: the lookup answers "none", then the first create lands
    // and the connection is lost again.
    server.lookupAnswersThen = () {
      server.docs['V-1'] = {
        'name': 'V-1',
        'mobile_uuid': uuid,
        'title': 'typo',
        'modified': '2026-01-01 10:00:59.000000',
      };
    };
    await engine().runOnce();
    server.offline = false;
    await engine().runOnce();
    expect(await outbox(), isEmpty);
    expect(server.docs['V-1']!['title'], 'corrected');
  });

  test('an expired login does not swallow the correction', () async {
    server.replyLost = 9;
    final uuid = await save({'title': 'typo'});
    await engine().runOnce();
    server.replyLost = 0;
    await save({'mobile_uuid': uuid, 'title': 'corrected'});

    // Signed out by the server: every request is answered with 401.
    server.expired = true;
    final signedOut = FrappeClient(
      'http://test',
      httpClient: MockClient(
        (_) async => http.Response(
          '{"exc_type":"AuthenticationError","exception":"x"}',
          401,
          headers: {'content-type': 'application/json'},
        ),
      ),
    );
    server.realLookup = (dt, u) => lookupByMobileUuid(signedOut, dt, u);
    await engine().runOnce();
    expect((await outbox()).single.errorCode, ErrorCode.NETWORK);

    // The same user signs in again.
    server
      ..expired = false
      ..realLookup = null;
    await engine().runOnce();
    expect(await outbox(), isEmpty);
    expect(server.docs['V-1']!['title'], 'corrected');
  });

  test('taking the server copy in a conflict replaces the local one', () async {
    final uuid = await save({'title': 'A'});
    await engine().runOnce();
    server.edit('V-1', {'title': 'server'});
    await save({'mobile_uuid': uuid, 'title': 'mine'});
    await db.update('outbox', {'state': 'conflict'});
    final row = (await outbox()).single;
    final controller = SyncController(
      outboxDao: OutboxDao(db),
      notifier: SyncStateNotifier(),
      runPull: () async => {},
      runPush: () async {},
      runPullForDoctypes: (_) async {},
      fetchSingleDoc: server.fetch,
      applySingleDoc: (dt, doc) =>
          repo.replaceWithServerDocument(doctype: dt, data: doc),
      resolveServerName: (_, u) async =>
          (await local(u))['server_name'] as String?,
    );
    await controller.resolveConflict(
      outboxId: row.id,
      action: ConflictAction.pullAndOverwriteLocal,
    );
    expect(await outbox(), isEmpty);
    expect((await local(uuid))['title'], 'server');
    expect((await local(uuid))['sync_status'], 'synced');
  });

  test('a create without a reply, edited on the server since: the device takes '
      'that edit, and the next save does not undo it', () async {
    server.replyLost = 9;
    final uuid = await save({'title': 'A', 'status': 'Open'});
    await engine().runOnce();
    server.replyLost = 0;
    server.edit('V-1', {'status': 'Approved'});
    // The pull is past the document after this.
    await repo.applyServerPage(
      doctype: 'Visit',
      rows: [
        {...server.docs['V-1']!},
      ],
    );
    await engine().runOnce();
    expect(await outbox(), isEmpty);
    final row = await local(uuid);
    expect((row['status'], row['sync_status']), ('Approved', 'synced'));

    await save({'mobile_uuid': uuid, 'title': 'B', 'status': row['status']});
    await engine().runOnce();
    expect(server.docs['V-1']!['title'], 'B');
    expect(server.docs['V-1']!['status'], 'Approved');
  });

  test('documents first: the same while the photo still waits', () async {
    server
      ..replyLost = 9
      ..uploadFails = true;
    final uuid = await save({
      'title': 'A',
      'status': 'Open',
      'photo': file('a.jpg'),
    });
    await engine(documentsFirst: true).runOnce();
    server.replyLost = 0;
    server.edit('V-1', {'status': 'Approved'});
    await engine(documentsFirst: true).runOnce();
    final row = await local(uuid);
    await save({
      'mobile_uuid': uuid,
      'title': 'B',
      'status': row['status'],
      'photo': row['photo'],
    });
    server.uploadFails = false;
    await engine(documentsFirst: true).runOnce();
    await engine(documentsFirst: true).runOnce();

    expect(await outbox(), isEmpty);
    final d = server.docs['V-1']!;
    expect(
      (d['title'], d['status'], d['photo']),
      ('B', 'Approved', '/files/a.jpg'),
    );
  });

  test('a value taken over in a merge is not sent back over a newer one when '
      'the reply is lost', () async {
    final uuid = await save({'title': 'A', 'status': 'Open'});
    await engine().runOnce();
    await save({'mobile_uuid': uuid, 'title': 'B', 'status': 'Open'});
    server
      ..edit('V-1', {'status': 'Checked'})
      ..replyLost = 9
      ..dropAfterLost = true;
    await engine().runOnce();
    expect(server.docs['V-1']!['title'], 'B');
    server
      ..replyLost = 0
      ..dropAfterLost = false
      ..edit('V-1', {'status': 'Approved'});
    await engine().runOnce();
    expect(await outbox(), isEmpty);
    expect(server.docs['V-1']!['status'], 'Approved');
  });

  test('a refused create that is deleted leaves the device at once', () async {
    server.refuseTitle = 'bad';
    final uuid = await save({'title': 'bad'});
    await engine().runOnce();
    await repo.deleteDocument(doctype: 'Visit', mobileUuid: uuid);
    expect(await outbox(), isEmpty);
    expect(await db.query('docs__visit'), isEmpty);
  });

  test('a create refused after a lost reply is looked up before it is '
      'deleted', () async {
    // The first try is stored without a reply. The second is refused.
    server.replyLost = 1;
    server.refuseTwin = true;
    final uuid = await save({'title': 'A'});
    await engine().runOnce();
    expect(server.docs, hasLength(1));
    await repo.deleteDocument(doctype: 'Visit', mobileUuid: uuid);
    await engine().runOnce();
    expect(server.docs, isEmpty);
    expect(await outbox(), isEmpty);
  });

  test('a record deleted while its create is on the way stays hidden until '
      'the delete has gone', () async {
    final uuid = await save({'title': 'A'});
    server.onSend = () async {
      server.onSend = null;
      await repo.deleteDocument(doctype: 'Visit', mobileUuid: uuid);
      server.onDelete = () => throw NetworkError(message: 'offline');
    };
    await engine().runOnce();
    expect((await local(uuid))['sync_status'], 'deleted');
    server.onDelete = null;
    await engine().runOnce();
    expect(server.docs, isEmpty);
    expect(await db.query('docs__visit'), isEmpty);
  });

  test(
    'taking the server copy also drops the file queued with the edit',
    () async {
      final uuid = await save({'title': 'A'});
      await engine().runOnce();
      await save({'mobile_uuid': uuid, 'title': 'B', 'photo': file('a.jpg')});
      await repo.replaceWithServerDocument(
        doctype: 'Visit',
        data: await server.fetch('Visit', 'V-1'),
      );
      final row = await local(uuid);
      expect(
        (row['title'], row['photo'], row['sync_status']),
        ('A', null, 'synced'),
      );
      expect(await db.query('pending_attachments'), isEmpty);
    },
  );
}

class _Server {
  final docs = <String, Map<String, dynamic>>{};
  Future<void> Function()? onSend;
  Future<void> Function()? onUpload;
  Future<void> Function()? onFetch;
  Future<void> Function()? onOffline;
  void Function()? lookupAnswersThen;
  void Function(Map<String, dynamic>)? onInsert;
  int replyLost = 0;
  bool dropAfterLost = false;
  bool _dropped = false;
  bool uploadFails = false;
  bool refusePut = false;
  bool refuseTwin = false;
  void Function()? onDelete;
  bool offline = false;
  String? refuseTitle;
  int lookups = 0;
  int sends = 0;
  int _names = 0;
  int _clock = 0;

  String _now() =>
      '2026-01-01 10:00:${(++_clock).toString().padLeft(2, '0')}.000000';

  void edit(String name, Map<String, dynamic> values) =>
      docs[name]!.addAll({...values, 'modified': _now()});

  bool expired = false;
  Future<Map<String, dynamic>?> Function(String, String)? realLookup;

  Future<Map<String, dynamic>?> lookup(String dt, String uuid) async {
    lookups++;
    if (realLookup != null) return realLookup!(dt, uuid);
    final hit = docs.values.where((d) => d['mobile_uuid'] == uuid).toList();
    final then = lookupAnswersThen;
    if (then != null && hit.isEmpty) {
      lookupAnswersThen = null;
      then();
      return null;
    }
    if (offline) throw NetworkError(message: 'offline');
    return hit.isEmpty ? null : {'name': hit.first['name']};
  }

  Future<Map<String, dynamic>> fetch(String dt, String name) async {
    final snapshot = {...docs[name]!};
    await onFetch?.call();
    return snapshot;
  }

  Future<Map<String, dynamic>> send(
    String method,
    Map<String, Object?> payload,
    String? name,
  ) async {
    sends++;
    await onSend?.call();
    if (offline) {
      await onOffline?.call();
      throw NetworkError(message: 'offline');
    }
    // dispatchHttpSend turns a 401 into this.
    if (expired) throw NetworkError(message: 'session expired');
    if (_dropped && dropAfterLost) throw NetworkError(message: 'dropped');
    if (refuseTitle != null && payload['title'] == refuseTitle) {
      throw ServerRejection(
        status: 417,
        rawBody: '{"exc_type":"ValidationError"}',
      );
    }
    if (method == 'POST') {
      final twin = docs.values.where(
        (d) => d['mobile_uuid'] == payload['mobile_uuid'],
      );
      if (twin.isNotEmpty) {
        if (!refuseTwin) throw TimeoutError(message: 'no reply');
        throw ServerRejection(
          status: 417,
          rawBody: '{"exc_type":"ValidationError"}',
        );
      }
      final id = 'V-${++_names}';
      // Frappe answers with every field of the document, empty ones as null.
      final doc = <String, dynamic>{
        for (final f in ['title', 'status', 'photo', 'photo2', 'site']) f: null,
        ...payload,
        'name': id,
      };
      onInsert?.call(doc);
      doc['modified'] = _now();
      docs[id] = doc;
      if (replyLost-- > 0) throw TimeoutError(message: 'no reply');
      return {...doc};
    }
    if (method == 'DELETE') {
      onDelete?.call();
      docs.remove(name);
      return const {};
    }
    final doc = docs[name]!;
    if (method == 'PUT' && refusePut) {
      throw ServerRejection(
        status: 417,
        rawBody: '{"exc_type":"ValidationError"}',
      );
    }
    if (payload['modified'] != doc['modified']) throw TimestampMismatchError();
    doc.addAll({...payload, 'modified': _now()});
    if (replyLost-- > 0) {
      _dropped = true;
      throw TimeoutError(message: 'no reply');
    }
    return {...doc};
  }

  Future<Map<String, dynamic>> upload(
    File file, {
    String? doctype,
    String? docname,
    String? fileName,
    bool isPrivate = true,
  }) async {
    await onUpload?.call();
    if (uploadFails || !file.existsSync()) {
      throw NetworkError(message: 'connection dropped');
    }
    return {'name': fileName, 'file_url': '/files/$fileName'};
  }
}
