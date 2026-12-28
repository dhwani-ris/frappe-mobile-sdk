import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/api/exceptions.dart';
import 'package:frappe_mobile_sdk/src/concurrency/concurrency_pool.dart';
import 'package:frappe_mobile_sdk/src/concurrency/write_queue.dart';
import 'package:frappe_mobile_sdk/src/database/app_database.dart';
import 'package:frappe_mobile_sdk/src/database/daos/outbox_dao.dart';
import 'package:frappe_mobile_sdk/src/database/daos/pending_attachment_dao.dart';
import 'package:frappe_mobile_sdk/src/models/doc_field.dart';
import 'package:frappe_mobile_sdk/src/models/doc_type_meta.dart';
import 'package:frappe_mobile_sdk/src/services/local_writer.dart';
import 'package:frappe_mobile_sdk/src/services/offline_repository.dart';
import 'package:frappe_mobile_sdk/src/sync/idempotency_strategy.dart';
import 'package:frappe_mobile_sdk/src/sync/push_engine.dart';
import 'package:frappe_mobile_sdk/src/sync/push_error.dart';
import 'package:frappe_mobile_sdk/src/sync/sync_state_notifier.dart';
import 'package:frappe_mobile_sdk/src/utils/media_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// `PushEngine.sendDocumentsBeforeAttachments`: a slow or stuck file must not
/// hold back the record it belongs to, and the record must not count as synced
/// until the file has arrived. Saves go through the real
/// [OfflineRepository.saveDocument], so markers, queue rows and merge bases are
/// the ones an app produces.
void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase appDb;
  late Database db;
  late OfflineRepository repo;
  late Directory tmp;
  late _Server server;
  late bool photoMandatory;
  String? photoRule;

  DocTypeMeta visitMeta() => DocTypeMeta(
    name: 'Visit',
    fields: [
      DocField(fieldname: 'title', fieldtype: 'Data', label: 'Title'),
      DocField(fieldname: 'status', fieldtype: 'Data', label: 'Status'),
      DocField(fieldname: 'front', fieldtype: 'Attach Image', label: 'Front'),
      DocField(
        fieldname: 'photo',
        fieldtype: 'Attach Image',
        label: 'Photo',
        reqd: photoMandatory,
        mandatoryDependsOn: photoRule,
      ),
      DocField(fieldname: 'back', fieldtype: 'Attach Image', label: 'Back'),
      DocField(
        fieldname: 'people',
        fieldtype: 'Table',
        label: 'People',
        options: 'Visit Person',
      ),
      DocField(
        fieldname: 'papers',
        fieldtype: 'Table',
        label: 'Papers',
        options: 'Visit Paper',
      ),
    ],
  );
  final childMetas = {
    'Visit Person': DocTypeMeta(
      name: 'Visit Person',
      isTable: true,
      fields: [DocField(fieldname: 'person', fieldtype: 'Data', label: 'P')],
    ),
    'Visit Paper': DocTypeMeta(
      name: 'Visit Paper',
      isTable: true,
      fields: [
        DocField(fieldname: 'label', fieldtype: 'Data', label: 'L'),
        DocField(fieldname: 'scan', fieldtype: 'Attach', label: 'Scan'),
      ],
    ),
  };
  DocTypeMeta metaOf(String dt) => childMetas[dt] ?? visitMeta();

  Future<void> provision() async {
    for (final dt in ['Visit', ...childMetas.keys]) {
      await db.insert('doctype_meta', {
        'doctype': dt,
        'metaJson': jsonEncode(metaOf(dt).toJson()),
        'isMobileForm': dt == 'Visit' ? 1 : 0,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    repo = OfflineRepository(
      appDb,
      localWriter: LocalWriter(db, (dt) async => metaOf(dt)),
      metaFetcher: (dt) async => metaOf(dt),
    );
    await repo.ensureSchemaForClosure(
      metas: {
        for (final dt in ['Visit', ...childMetas.keys]) dt: metaOf(dt),
      },
      childDoctypes: childMetas.keys.toSet(),
    );
  }

  setUp(() async {
    appDb = await AppDatabase.inMemoryDatabase();
    db = appDb.rawDatabase;
    tmp = await Directory.systemTemp.createTemp('docs_first');
    MediaStore.overrideRootForTest(tmp.path);
    server = _Server();
    photoMandatory = false;
    photoRule = null;
    await provision();
  });

  tearDown(() async {
    await appDb.close();
    MediaStore.overrideRootForTest(null);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  PushEngine engine({
    bool documentsFirst = true,
    PayloadTransformerFn? transformer,
    int maxConcurrent = 1,
    bool writeQueue = false,
  }) => PushEngine(
    db: db,
    outboxDao: OutboxDao(db),
    attachmentDao: PendingAttachmentDao(db),
    metaDao: appDb.doctypeMetaDao,
    pool: ConcurrencyPool(maxConcurrent: maxConcurrent),
    notifier: SyncStateNotifier(),
    idempotencyStrategy: IdempotencyStrategy(serverHasDedupHook: true),
    metaResolver: (dt) async => metaOf(dt),
    childMetaResolver: (dt) async => metaOf(dt),
    send: server.send,
    serverFetcher: (_, name) async => {...server.docs[name]!},
    resolveServerName: (_, _) async => null,
    attachmentUploader: server.upload,
    payloadTransformer: transformer,
    writeQueueResolver: writeQueue
        ? (dt) => WriteQueue(db: db, doctype: dt)
        : null,
    sendDocumentsBeforeAttachments: documentsFirst,
    attachmentBackoff: const [Duration.zero],
    networkBackoff: const [Duration.zero],
  );

  String file(String name) =>
      (File('${tmp.path}/$name')..writeAsStringSync(name)).path;

  Future<void> save(String uuid, Map<String, dynamic> data) =>
      repo.saveDocument(doctype: 'Visit', data: {'mobile_uuid': uuid, ...data});

  Future<Map<String, Object?>> local(String uuid) async => (await db.query(
    'docs__visit',
    where: 'mobile_uuid = ?',
    whereArgs: [uuid],
  )).single;

  Future<List<Map<String, Object?>>> outbox() => db.query('outbox');

  Future<void> retryAll() => db.update('outbox', {'state': 'pending'});

  test('off by default: attachments still go first', () async {
    await save('v1', {'title': 'A', 'photo': file('a.jpg')});
    await engine(documentsFirst: false).runOnce();
    expect(server.log, ['upload a.jpg', 'POST A']);
    expect(server.sent.single['photo'], '/files/a.jpg');
  });

  for (final writeQueue in [false, true]) {
    test('every document goes before any attachment '
        '(write queue: $writeQueue)', () async {
      await save('v1', {'title': 'A', 'photo': file('a.jpg')});
      await save('v2', {'title': 'B', 'photo': file('b.jpg')});
      await save('v3', {'title': 'C'});
      await engine(writeQueue: writeQueue).runOnce();

      expect(server.log, [
        'POST A',
        'POST B',
        'POST C',
        'upload a.jpg',
        'PUT V-1',
        'upload b.jpg',
        'PUT V-2',
      ]);
      expect(server.sent.toString(), isNot(contains('pending:')));
      expect(server.docs['V-1']!['photo'], '/files/a.jpg');
      expect((await local('v1'))['photo'], '/files/a.jpg');
      expect((await local('v1'))['sync_status'], 'synced');
      expect(await outbox(), isEmpty);
    });
  }

  test('a stuck attachment leaves the document on the server, '
      'and not synced on the device', () async {
    server.uploadFails = true;
    await save('v1', {'title': 'A', 'photo': file('a.jpg')});
    await save('v2', {'title': 'B'});
    await engine().runOnce();

    expect(server.docs.keys, ['V-1', 'V-2']);
    expect(server.sent.first.containsKey('photo'), isFalse);
    expect((await local('v1'))['sync_status'], 'dirty');
    expect((await local('v2'))['sync_status'], 'synced');
    final row = (await outbox()).single;
    expect(row['state'], 'blocked');
    expect(row['error_message'], contains('a.jpg'));
    expect((await repo.getDirtyDocuments()).map((d) => d.localId), ['v1']);

    // Retrying sends the attachment only; the document is not created again.
    server.uploadFails = false;
    server.log.clear();
    await retryAll();
    await engine().runOnce();
    expect(server.log, ['upload a.jpg', 'PUT V-1']);
    expect((await local('v1'))['sync_status'], 'synced');
  });

  test('an edit is not held back by an attachment that is stuck', () async {
    server.uploadFails = true;
    await save('v1', {'title': 'A', 'photo': file('a.jpg')});
    await engine().runOnce();
    final row = await local('v1');
    await save('v1', {'title': 'A2', 'photo': row['photo']});
    await engine().runOnce();

    expect(server.docs['V-1']!['title'], 'A2');
    expect((await local('v1'))['sync_status'], 'dirty');
    expect((await outbox()).single['state'], 'blocked');
  });

  test(
    'a document saved while an attachment waits is sent before it',
    () async {
      server.uploadFails = true;
      await save('v1', {'title': 'A', 'photo': file('a.jpg')});
      await engine().runOnce();
      await save('v2', {'title': 'B'});

      server.uploadFails = false;
      server.log.clear();
      await engine().runOnce();
      expect(server.log, ['POST B', 'upload a.jpg', 'PUT V-1']);
    },
  );

  test(
    'edits made on the server while an attachment waited are kept',
    () async {
      server.uploadFails = true;
      await save('v1', {
        'title': 'A',
        'status': 'Open',
        'photo': file('a.jpg'),
        'people': [
          {'person': 'one'},
        ],
      });
      await engine().runOnce();
      server.edit('V-1', {
        'status': 'Approved',
        'people': [
          {'person': 'one, corrected'},
        ],
      });

      server.uploadFails = false;
      await retryAll();
      await engine().runOnce();

      final doc = server.docs['V-1']!;
      expect(doc['photo'], '/files/a.jpg');
      expect(doc['status'], 'Approved');
      expect((doc['people'] as List).single['person'], 'one, corrected');
      expect((await local('v1'))['status'], 'Approved');
      expect(await outbox(), isEmpty);
    },
  );

  test('an attachment in a child row follows its document', () async {
    await save('v1', {
      'title': 'A',
      'papers': [
        {'label': 'x', 'scan': file('x.pdf')},
        {'label': 'y'},
      ],
    });
    await engine().runOnce();

    expect(server.log, ['POST A', 'upload x.pdf', 'PUT V-1']);
    expect(server.sent.toString(), isNot(contains('pending:')));
    final first = (server.sent.first['papers'] as List).first as Map;
    expect(first['label'], 'x');
    expect(first.containsKey('scan'), isFalse);
    final papers = server.docs['V-1']!['papers'] as List;
    expect(papers.map((p) => (p as Map)['label']), ['x', 'y']);
    expect((papers.first as Map)['scan'], '/files/x.pdf');
  });

  test('replacing a photo keeps the old one on the server until the new one '
      'has uploaded', () async {
    await save('v1', {'title': 'A', 'photo': file('a.jpg')});
    await engine().runOnce();
    server.uploadFails = true;
    await save('v1', {'title': 'A2', 'photo': file('b.jpg')});
    await engine().runOnce();
    expect(server.docs['V-1']!['title'], 'A2');
    expect(server.docs['V-1']!['photo'], '/files/a.jpg');

    server.uploadFails = false;
    await retryAll();
    await engine().runOnce();
    expect(server.docs['V-1']!['photo'], '/files/b.jpg');
  });

  test(
    'the app closing after the document was accepted loses nothing',
    () async {
      await save('v1', {'title': 'A', 'photo': file('a.jpg')});
      server.uploadFails = true;
      await engine().runOnce();
      // As left by a process killed during the upload.
      await db.update('outbox', {'state': 'in_flight'});
      await db.update('pending_attachments', {'state': 'uploading'});

      server.uploadFails = false;
      server.log.clear();
      await engine().runOnce();
      expect(server.log, ['upload a.jpg', 'PUT V-1']);
      expect(await outbox(), isEmpty);
    },
  );

  for (final documentsFirst in [false, true]) {
    test('a document deleted while its attachment waits is deleted on the '
        'server (documents first: $documentsFirst)', () async {
      await save('v1', {'title': 'A'});
      await engine(documentsFirst: documentsFirst).runOnce();
      server.uploadFails = true;
      await save('v1', {'title': 'A', 'photo': file('a.jpg')});
      await engine(documentsFirst: documentsFirst).runOnce();
      await repo.deleteDocument(doctype: 'Visit', mobileUuid: 'v1');
      await engine(documentsFirst: documentsFirst).runOnce();
      expect(server.docs, isEmpty);
      expect(await outbox(), isEmpty);
    });
  }

  test(
    'an edit saved while the document is in flight keeps its attachment',
    () async {
      await save('v1', {'title': 'A', 'photo': file('a.jpg')});
      await engine().runOnce();
      server.onSend = () async {
        server.onSend = null;
        final row = await local('v1');
        await save('v1', {'title': 'A3', 'photo': row['photo']});
      };
      await save('v1', {'title': 'A2', 'photo': file('b.jpg')});
      await engine().runOnce();
      await engine().runOnce();
      expect(server.docs['V-1']!['title'], 'A3');
      expect(server.docs['V-1']!['photo'], '/files/b.jpg');
      expect(await outbox(), isEmpty);
      expect((await local('v1'))['sync_status'], 'synced');
    },
  );

  for (final documentsFirst in [false, true]) {
    test('a submit waits for an attachment that did not upload '
        '(documents first: $documentsFirst)', () async {
      await save('v1', {'title': 'A'});
      await engine(documentsFirst: documentsFirst).runOnce();
      server.log.clear();
      // One dropped upload; the next one works.
      server.uploadDrops = 1;
      await save('v1', {'title': 'A', 'photo': file('a.jpg'), 'docstatus': 1});
      await engine(documentsFirst: documentsFirst).runOnce();
      expect(server.log, ['upload a.jpg']);

      await engine(documentsFirst: documentsFirst).runOnce();
      expect(server.log.where((l) => l == 'SUBMIT V-1'), hasLength(1));
      expect(server.log.last, 'SUBMIT V-1');
      expect(server.docs['V-1']!['photo'], '/files/a.jpg');
      expect(await outbox(), isEmpty);
    });
  }

  test('a submit waits for an attachment the server refused, and goes once '
      'after the user removes it', () async {
    await save('v1', {'title': 'A'});
    await engine().runOnce();
    server.log.clear();
    server.refuses.add('a.jpg');
    await save('v1', {'title': 'B', 'photo': file('a.jpg'), 'docstatus': 1});
    await engine().runOnce();
    await engine().runOnce();
    expect(server.log, ['upload a.jpg']);

    await save('v1', {'title': 'B', 'photo': null, 'docstatus': 1});
    await engine().runOnce();
    expect(server.log.last, 'SUBMIT V-1');
    expect(server.log.where((l) => l == 'SUBMIT V-1'), hasLength(1));
    expect(server.docs['V-1']!['title'], 'B');
    expect(await outbox(), isEmpty);
  });

  group('several attachments', () {
    Future<void> saveThree() => save('v1', {
      'title': 'A',
      'front': file('front.jpg'),
      'photo': file('photo.jpg'),
      'back': file('back.jpg'),
    });

    test('one the server refuses does not keep the others off the '
        'document', () async {
      server.refuses.add('photo.jpg');
      await saveThree();
      await engine().runOnce();

      final doc = server.docs['V-1']!;
      expect(doc['front'], '/files/front.jpg');
      expect(doc['back'], '/files/back.jpg');
      expect(doc.containsKey('photo'), isFalse);
      expect(server.sent.toString(), isNot(contains('pending:')));
      final row = (await outbox()).single;
      expect(row['state'], 'blocked');
      expect(row['error_message'], contains('photo.jpg'));
      expect((await local('v1'))['sync_status'], 'dirty');

      // Nothing is sent again until the user deals with the refused file.
      server.log.clear();
      await engine().runOnce();
      expect(server.log, isEmpty);

      final row1 = await local('v1');
      await save('v1', {
        'title': 'A',
        'front': row1['front'],
        'photo': file('smaller.jpg'),
        'back': row1['back'],
      });
      await engine().runOnce();
      expect(server.docs['V-1']!['photo'], '/files/smaller.jpg');
      expect(server.docs['V-1']!['front'], '/files/front.jpg');
      expect(await outbox(), isEmpty);
      expect((await local('v1'))['sync_status'], 'synced');
    });

    test('one the server refuses does not stop a later upload that was '
        'dropped', () async {
      server.refuses.add('front.jpg');
      server.stuck.add('back.jpg');
      await saveThree();
      await engine().runOnce();
      expect(server.docs['V-1']!['photo'], '/files/photo.jpg');
      expect(server.docs['V-1']!.containsKey('back'), isFalse);

      server.stuck.clear();
      await engine().runOnce();
      expect(server.docs['V-1']!['back'], '/files/back.jpg');
      expect((await outbox()).single['error_message'], contains('front.jpg'));
    });

    test('one that never uploads does not keep the others off the document, '
        'and the document is not saved again while it is stuck', () async {
      server.stuck.add('front.jpg');
      await saveThree();
      await engine().runOnce();
      expect(server.log, ['POST A', 'upload front.jpg']);

      server.log.clear();
      await engine().runOnce();
      expect(server.log, [
        'upload photo.jpg',
        'upload back.jpg',
        'upload front.jpg',
        'PUT V-1',
      ]);
      expect(server.docs['V-1']!['photo'], '/files/photo.jpg');
      expect(server.docs['V-1']!['back'], '/files/back.jpg');

      server.log.clear();
      await engine().runOnce();
      expect(server.log, ['upload front.jpg']);

      server.stuck.clear();
      await engine().runOnce();
      expect(server.docs['V-1']!['front'], '/files/front.jpg');
      expect(await outbox(), isEmpty);
    });

    test('the uploaded ones are sent again when that request was '
        'dropped', () async {
      server.refuses.add('front.jpg');
      server.putDrops = 2;
      await saveThree();
      await engine().runOnce();
      expect(server.docs['V-1']!.containsKey('photo'), isFalse);

      await engine().runOnce();
      expect(server.docs['V-1']!['photo'], '/files/photo.jpg');
      expect((await outbox()).single['state'], 'blocked');
    });

    // What the user or the phone can do between the upload and the save that
    // puts the files on the document. In each case the row no longer says that
    // the last save failed.
    for (final (what, act) in <(String, Future<void> Function())>[
      (
        'the user tapped Retry after the save was dropped',
        () async {
          server.putDrops = 2;
          await engine().runOnce();
          final row = (await outbox()).single;
          await OutboxDao(db).resetToPending(row['id']! as int);
        },
      ),
      (
        'the user tapped Retry after the server broke down',
        () async {
          server.putBreaks = true;
          await engine().runOnce();
          final row = (await outbox()).single;
          expect(row['state'], 'failed');
          await OutboxDao(db).resetToPending(row['id']! as int);
        },
      ),
      (
        'the app was closed after the upload',
        () async {
          server.putDrops = 2;
          await engine().runOnce();
          await db.update('outbox', {
            'state': 'in_flight',
            'error_code': null,
            'error_message': null,
          });
        },
      ),
    ]) {
      test('the uploaded ones still reach the document when $what', () async {
        server.refuses.add('front.jpg');
        await saveThree();
        await act();
        expect(server.docs['V-1']!.containsKey('photo'), isFalse);

        await engine().runOnce();
        expect(server.docs['V-1']!['photo'], '/files/photo.jpg');
        expect(server.docs['V-1']!['back'], '/files/back.jpg');
        expect(
          server.log.where((l) => l.startsWith('upload')),
          ['upload front.jpg', 'upload photo.jpg', 'upload back.jpg'],
          reason: 'each file is uploaded once',
        );
        final row = (await outbox()).single;
        expect(row['state'], 'blocked');
        expect(row['error_message'], contains('front.jpg'));

        // Known now: nothing more goes until the user acts.
        server.log.clear();
        await engine().runOnce();
        expect(server.log, isEmpty);
      });
    }

    test(
      'a save whose reply was lost puts them on the document once',
      () async {
        server.refuses.add('front.jpg');
        server.putRepliesLost = 1;
        await saveThree();
        await engine().runOnce();
        await engine().runOnce();

        expect(server.docs['V-1']!['photo'], '/files/photo.jpg');
        expect(server.docs['V-1']!['back'], '/files/back.jpg');
        expect(server.docs, hasLength(1));
        expect(server.log.where((l) => l.startsWith('upload')), hasLength(3));
        expect((await outbox()).single['state'], 'blocked');
        server.log.clear();
        await engine().runOnce();
        expect(server.log, isEmpty);
      },
    );

    test('two that failed before take turns, so one that never uploads does '
        'not keep the other waiting for good', () async {
      server.stuck.addAll(['front.jpg', 'photo.jpg']);
      await saveThree();
      await engine().runOnce();
      await engine().runOnce();
      // Only the first one is really stuck.
      server.stuck.remove('photo.jpg');
      await engine().runOnce();
      await engine().runOnce();
      await engine().runOnce();
      expect(server.docs['V-1']!['photo'], '/files/photo.jpg');
      expect(server.docs['V-1']!['back'], '/files/back.jpg');
      expect((await outbox()).single['error_message'], contains('front.jpg'));
    });

    test('a mandatory one that is replaced while it uploads is not left off '
        'the document', () async {
      photoMandatory = true;
      await provision();
      await saveThree();
      server.onUpload = () async {
        server.onUpload = null;
        final row = await local('v1');
        await save('v1', {
          'title': 'A',
          'front': row['front'],
          'photo': file('better.jpg'),
          'back': row['back'],
        });
      };
      await engine().runOnce();
      await engine().runOnce();
      for (final payload in server.sent) {
        expect(payload['photo'], isNot(null), reason: '$payload');
      }
      expect(server.docs['V-1']!['photo'], '/files/better.jpg');
    });

    test('a child row removed with its refused attachment no longer holds the '
        'document', () async {
      server.refuses.add('x.pdf');
      await save('v1', {
        'title': 'A',
        'papers': [
          {'label': 'x', 'scan': file('x.pdf')},
          {'label': 'y', 'scan': file('y.pdf')},
        ],
      });
      await engine().runOnce();
      final y = (await db.query(
        'docs__visit_paper',
        where: "label = 'y'",
      )).single;
      await save('v1', {
        'title': 'A',
        'papers': [
          {
            'label': 'y',
            'scan': y['scan'],
            'mobile_uuid': y['mobile_uuid'],
            'name': y['server_name'],
          },
        ],
      });
      await engine().runOnce();
      expect(await outbox(), isEmpty);
      expect((await local('v1'))['sync_status'], 'synced');
    });

    test('the uploaded ones reach a document that was edited on the '
        'server', () async {
      server.uploadFails = true;
      await saveThree();
      await engine().runOnce();
      server.edit('V-1', {'status': 'Approved'});

      server.uploadFails = false;
      server.refuses.add('front.jpg');
      await engine().runOnce();
      expect(server.docs['V-1']!['photo'], '/files/photo.jpg');
      expect(server.docs['V-1']!['status'], 'Approved');
      expect((await outbox()).single['state'], 'blocked');
    });

    test('a transformer that submits does not do so without the stuck '
        'one', () async {
      server.stuck.add('front.jpg');
      await saveThree();
      await engine().runOnce();
      // The document is there as a draft; the app now submits on push.
      await engine(transformer: (_, p, _) => {...p, 'docstatus': 1}).runOnce();
      expect(server.docs['V-1']!['docstatus'], 0);
      expect((await outbox()).single['state'], 'blocked');
    });

    test(
      'a refused one in a child row leaves the other rows complete',
      () async {
        server.refuses.add('x.pdf');
        await save('v1', {
          'title': 'A',
          'papers': [
            {'label': 'x', 'scan': file('x.pdf')},
            {'label': 'y', 'scan': file('y.pdf')},
          ],
        });
        await engine().runOnce();

        final papers = server.docs['V-1']!['papers'] as List;
        expect(papers.map((p) => (p as Map)['label']), ['x', 'y']);
        expect((papers.last as Map)['scan'], '/files/y.pdf');
        expect(server.sent.toString(), isNot(contains('pending:')));
        expect((await outbox()).single['state'], 'blocked');
      },
    );

    test('without documents first, the document still waits for all of '
        'them', () async {
      server.refuses.add('front.jpg');
      await saveThree();
      await engine(documentsFirst: false).runOnce();
      // The rest are uploaded, so replacing the refused one is quick.
      expect(server.log, [
        'upload front.jpg',
        'upload photo.jpg',
        'upload back.jpg',
      ]);
      expect(server.docs, isEmpty);
    });

    for (final trouble in ['refused', 'dropped']) {
      test('a mandatory one goes with the document although an optional one '
          'before it was $trouble', () async {
        photoMandatory = true;
        await provision();
        (trouble == 'refused' ? server.refuses : server.stuck).add('front.jpg');
        await saveThree();
        await engine().runOnce();

        expect(server.log.take(2), ['upload photo.jpg', 'POST A']);
        expect(server.sent.first['photo'], '/files/photo.jpg');
        expect(server.sent.toString(), isNot(contains('pending:')));
        expect((await outbox()).single['state'], 'blocked');

        server.refuses.clear();
        server.stuck.clear();
        await db.update('pending_attachments', {
          'state': 'pending',
        }, where: "state = 'rejected'");
        await engine().runOnce();
        final doc = server.docs['V-1']!;
        expect(doc['front'], '/files/front.jpg');
        expect(doc['back'], '/files/back.jpg');
        expect(await outbox(), isEmpty);
      });
    }

    test('the document waits while a mandatory one does not upload', () async {
      photoMandatory = true;
      await provision();
      server.stuck.add('photo.jpg');
      await saveThree();
      await engine().runOnce();
      expect(server.docs, isEmpty);
      expect((await outbox()).single['error_message'], contains('photo.jpg'));
    });
  });

  group('attachments still go first when', () {
    test('the attachment is mandatory', () async {
      photoMandatory = true;
      await provision();
      await save('v1', {'title': 'A', 'photo': file('a.jpg')});
      await engine().runOnce();
      expect(server.log, ['upload a.jpg', 'POST A']);
    });

    test('a rule can make the attachment mandatory', () async {
      photoRule = "eval:doc.title == 'A'";
      await provision();
      await save('v1', {'title': 'A', 'photo': file('a.jpg')});
      await engine().runOnce();
      expect(server.log, ['upload a.jpg', 'POST A']);
    });

    test('the document is about to be submitted', () async {
      await save('v1', {'title': 'A', 'photo': file('a.jpg'), 'docstatus': 1});
      await engine().runOnce();
      expect(server.log, ['upload a.jpg', 'POST A', 'SUBMIT V-1']);
    });

    test('the document is about to be submitted and a payload transformer '
        'leaves that out', () async {
      await save('v1', {'title': 'A', 'photo': file('a.jpg'), 'docstatus': 1});
      await engine(
        transformer: (_, p, _) => {...p}..remove('docstatus'),
      ).runOnce();
      expect(server.log, ['upload a.jpg', 'POST A', 'SUBMIT V-1']);
    });

    test('a payload transformer submits it', () async {
      await save('v1', {'title': 'A', 'photo': file('a.jpg')});
      await engine(transformer: (_, p, _) => {...p, 'docstatus': 1}).runOnce();
      expect(server.log, ['upload a.jpg', 'POST A']);
    });
  });
}

/// The parts of Frappe that matter here: names, `modified` checks, partial
/// updates, and child tables that are replaced as a whole when sent.
class _Server {
  final docs = <String, Map<String, dynamic>>{};
  final sent = <Map<String, Object?>>[];
  final log = <String>[];
  bool uploadFails = false;
  int uploadDrops = 0;
  int putDrops = 0;

  /// The next saves are stored, but their reply is lost.
  int putRepliesLost = 0;

  /// Answers the next save with an internal error instead of storing it.
  bool putBreaks = false;

  /// Names of the files the server will not take.
  final refuses = <String>{};

  /// Names of the files whose upload never gets through.
  final stuck = <String>{};
  Future<void> Function()? onSend;
  Future<void> Function()? onUpload;
  int _names = 0;
  int _clock = 0;

  String _now() =>
      '2026-01-01 10:00:${(++_clock).toString().padLeft(2, '0')}.000000';

  void edit(String name, Map<String, dynamic> values) =>
      docs[name]!.addAll({...values, 'modified': _now()});

  Future<Map<String, dynamic>> send(
    String method,
    Map<String, Object?> payload,
    String? name,
  ) async {
    await onSend?.call();
    if (method == 'POST') {
      log.add('POST ${payload['title']}');
      sent.add(payload);
      final id = 'V-${++_names}';
      docs[id] = {...payload, 'name': id, 'modified': _now()};
      return {...docs[id]!};
    }
    log.add('$method $name');
    if (method == 'DELETE') {
      docs.remove(name);
      return const {};
    }
    final doc = docs[name]!;
    if (method == 'PUT') {
      if (putDrops-- > 0) throw NetworkError(message: 'connection dropped');
      if (putBreaks) {
        putBreaks = false;
        throw ServerRejection(status: 500, rawBody: '{}');
      }
      sent.add(payload);
      if (payload['modified'] != doc['modified']) {
        throw TimestampMismatchError();
      }
      doc.addAll({...payload, 'modified': _now()});
      if (putRepliesLost-- > 0) throw TimeoutError(message: 'no reply');
    } else {
      doc.addAll({'docstatus': 1, 'modified': _now()});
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
    log.add('upload $fileName');
    await onUpload?.call();
    if (refuses.contains(fileName)) {
      throw ValidationException('File size exceeded', {
        'exc_type': 'MaxFileSizeReachedError',
      });
    }
    if (uploadFails || stuck.contains(fileName) || uploadDrops-- > 0) {
      throw NetworkError(message: 'connection dropped');
    }
    return {'name': fileName, 'file_url': '/files/$fileName'};
  }
}
