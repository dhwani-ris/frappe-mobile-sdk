import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/api/create_idempotency.dart';
import 'package:frappe_mobile_sdk/src/database/daos/pending_attachment_dao.dart';
import 'package:frappe_mobile_sdk/src/models/doc_field.dart';
import 'package:frappe_mobile_sdk/src/models/doc_type_meta.dart';
import 'package:frappe_mobile_sdk/src/models/outbox_row.dart';
import 'package:frappe_mobile_sdk/src/sync/push_error.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'offline_push_fixture.dart';

/// Saves and retries around a record's first push.
void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  final visit = DocTypeMeta(
    name: 'Visit',
    fields: [
      DocField(fieldname: 'title', fieldtype: 'Data'),
      DocField(fieldname: 'note', fieldtype: 'Data'),
    ],
  );

  late OfflinePushFixture fx;

  /// The one document of the test server, or null.
  Map<String, dynamic>? stored;

  Map<String, dynamic> store(Map<String, Object?> payload) => stored = {
    ...?stored,
    ...payload,
    'name': 'V-1',
    'modified': '2026-01-0${fx.calls.length} 00:00:00',
  };

  Future<void> connect(DocTypeMeta meta) async {
    fx = await OfflinePushFixture.create([meta]);
    stored = null;
    fx.lookupByUuid = (_, uuid) async =>
        stored?['mobile_uuid'] == uuid ? {'name': 'V-1'} : null;
    fx.fetch = (_, _) async => stored!;
    fx.onSend = (_, payload, _) async => store(payload);
  }

  setUp(() => connect(visit));

  Future<String> save(String title, {String? uuid, String note = ''}) =>
      fx.repo.saveDocument(
        doctype: 'Visit',
        data: {'mobile_uuid': ?uuid, 'title': title, 'note': note},
      );

  /// The server saves the record, but no attempt gets its reply.
  void loseReplies() => fx.onSend = (_, payload, _) async {
    store(payload);
    throw TimeoutError(message: 'no reply');
  };

  test('an edit made while the first push runs is sent as an update '
      '(#167)', () async {
    final reply = Completer<void>();
    fx.onSend = (_, payload, _) async {
      if (fx.calls.length == 1) await reply.future;
      return store(payload);
    };
    final uuid = await save('first');
    final push = fx.engine.runOnce();
    while (fx.calls.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await save('second', uuid: uuid);
    reply.complete();
    await push;
    await fx.engine.runOnce();

    expect(fx.calls.map((c) => c.$1), ['POST', 'PUT']);
    expect(fx.calls.last.$3, 'V-1');
    expect(stored!['title'], 'second');
    expect((await fx.row('docs__visit', uuid))['sync_status'], 'synced');
    expect(await fx.outboxRows(), isEmpty);
  });

  test(
    'a value cleared while the first push runs is cleared on the server',
    () async {
      final reply = Completer<void>();
      fx.onSend = (_, payload, _) async {
        if (fx.calls.length == 1) await reply.future;
        return store(payload);
      };
      final uuid = await save('t');
      await save('t', uuid: uuid, note: 'typed later');
      final push = fx.engine.runOnce();
      while (fx.calls.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await save('t', uuid: uuid);
      reply.complete();
      await push;
      await fx.engine.runOnce();

      expect(stored!['note'], '');
    },
  );

  test('two create rows left by a crash make one create and one '
      'update', () async {
    final uuid = await save('first');
    await fx.db.rawDatabase.update('outbox', {
      'state': OutboxState.inFlight.wireName,
    });
    await save('second', uuid: uuid);
    expect(await fx.outboxRows(), hasLength(2));

    await fx.engine.runOnce();

    expect(fx.calls.map((c) => c.$1), ['POST', 'PUT']);
    expect(await fx.outboxRows(), isEmpty);
  });

  test('a create whose reply was lost is not sent again (#169)', () async {
    loseReplies();
    final uuid = await save('first');
    await fx.engine.runOnce();
    final posts = fx.calls.length;
    expect((await fx.outboxRows()).single.state, OutboxState.failed);

    fx.onSend = (_, _, _) async => fail('the record is already there');
    await fx.engine.runOnce();

    expect(fx.calls, hasLength(posts));
    final row = await fx.row('docs__visit', uuid);
    expect(row['server_name'], 'V-1');
    expect(row['sync_status'], 'synced');
    expect(await fx.outboxRows(), isEmpty);
  });

  test('a correction saved after a lost reply reaches the server '
      '(#170)', () async {
    loseReplies();
    final uuid = await save('typo', note: 'same');
    await fx.engine.runOnce();
    final posts = fx.calls.length;

    fx.onSend = (_, payload, _) async => store(payload);
    await save('corrected', uuid: uuid, note: 'same');
    stored!['note'] = 'edited on the server';
    await fx.engine.runOnce();

    expect(fx.calls.skip(posts).map((c) => c.$1), ['PUT']);
    expect(stored!['title'], 'corrected');
    expect(stored!['note'], 'edited on the server');
    expect((await fx.row('docs__visit', uuid))['sync_status'], 'synced');
    expect(await fx.outboxRows(), isEmpty);
  });

  test('saved twice before the first push, its reply lost: a value changed '
      'back to the first one reaches the server', () async {
    loseReplies();
    final uuid = await save('first');
    await save('second', uuid: uuid);
    await fx.engine.runOnce();

    fx.onSend = (_, payload, _) async => store(payload);
    await save('first', uuid: uuid);
    await fx.engine.runOnce();

    expect(stored!['title'], 'first');
    expect(await fx.outboxRows(), isEmpty);
  });

  test('saved twice before the first push, its reply lost, not edited since: '
      'no update, which a user who may only create cannot send', () async {
    loseReplies();
    final uuid = await save('first');
    await save('second', uuid: uuid);
    await fx.engine.runOnce();
    fx.calls.clear();

    fx.onSend = (_, payload, _) async => store(payload);
    await fx.engine.runOnce();

    expect(fx.calls, isEmpty);
    expect((await fx.row('docs__visit', uuid))['sync_status'], 'synced');
    expect(await fx.outboxRows(), isEmpty);
  });

  // The lookup finds nothing, then the server commits the first version. These
  // are the ways in which it answers the second create.
  for (final (what, dedupHook, autoname, answer)
      in <(String, bool, String?, Map<String, dynamic> Function())>[
        (
          'the create guard returns the record',
          true,
          null,
          () => asResolvedExisting({'name': 'V-1', 'title': 'typo'}),
        ),
        (
          'the server refuses a duplicate and names it',
          true,
          null,
          () => throw DuplicateEntryError(existingName: 'V-1'),
        ),
        (
          'the server refuses a duplicate without a name',
          true,
          null,
          () => throw DuplicateEntryError(),
        ),
        (
          'the server refuses a duplicate of a record named by its uuid',
          true,
          'field:mobile_uuid',
          () => throw DuplicateEntryError(),
        ),
        (
          'the reply is lost again',
          false,
          null,
          () => throw TimeoutError(message: 'no reply'),
        ),
      ]) {
    test('the earlier create lands after the lookup and before the second one: '
        'the edit follows as an update ($what)', () async {
      await connect(
        DocTypeMeta(name: 'Visit', autoname: autoname, fields: visit.fields),
      );
      fx.serverHasDedupHook = dedupHook;
      fx.onSend = (_, _, _) async => throw TimeoutError(message: 'no reply');
      final uuid = await save('typo');
      await fx.engine.runOnce();
      await save('corrected', uuid: uuid);
      fx.calls.clear();

      fx.onSend = (method, payload, _) async {
        if (method == 'PUT') return store(payload);
        store({...payload, 'title': 'typo'});
        return answer();
      };
      await fx.engine.runOnce();
      await fx.engine.runOnce();

      expect(fx.calls.map((c) => c.$1), ['POST', 'PUT']);
      expect(stored!['title'], 'corrected');
      expect((await fx.row('docs__visit', uuid))['sync_status'], 'synced');
      expect(await fx.outboxRows(), isEmpty);
    });
  }

  test('a first create does not ask the server first', () async {
    var lookups = 0;
    fx.lookupByUuid = (_, _) async {
      lookups++;
      return null;
    };
    await save('first');
    await fx.engine.runOnce();

    expect(fx.calls.map((c) => c.$1), ['POST']);
    expect(lookups, 0);
  });

  test(
    'a second create row left by an older version is sent as an update',
    () async {
      final uuid = await save('first');
      fx.onSend = (_, payload, _) async => store(payload);
      await fx.engine.runOnce();
      await save('second', uuid: uuid);
      await fx.db.rawDatabase.update('outbox', {
        'operation': OutboxOperation.insert.wireName,
      });
      fx.calls.clear();
      await fx.engine.runOnce();

      expect(fx.calls.map((c) => c.$1), ['PUT']);
      expect(stored!['title'], 'second');
      expect(await fx.outboxRows(), isEmpty);
    },
  );

  test('a create that never arrived is sent again', () async {
    fx.onSend = (_, _, _) async => throw NetworkError(message: 'offline');
    await save('first');
    await fx.engine.runOnce();
    fx.calls.clear();

    fx.onSend = (_, payload, _) async => store(payload);
    await fx.engine.runOnce();

    expect(fx.calls.map((c) => c.$1), ['POST']);
    expect(await fx.outboxRows(), isEmpty);
  });

  test('the server has the record but it cannot be read now: wait, do not '
      'create a second one', () async {
    loseReplies();
    await save('first');
    await fx.engine.runOnce();
    fx.calls.clear();

    fx.fetch = (_, _) async => throw Exception('connection reset');
    await fx.engine.runOnce();

    expect(fx.calls, isEmpty);
    final row = (await fx.outboxRows()).single;
    expect(row.state, OutboxState.failed);
    expect(row.errorCode, ErrorCode.NETWORK);
  });

  test('nobody can say whether the server has it: wait, do not create a second '
      'one', () async {
    loseReplies();
    final uuid = await save('first');
    await fx.engine.runOnce();
    fx.calls.clear();

    fx.lookupByUuid = (_, _) async => throw NetworkError(message: 'offline');
    await fx.engine.runOnce();
    expect(fx.calls, isEmpty);
    expect((await fx.outboxRows()).single.errorCode, ErrorCode.NETWORK);

    fx.lookupByUuid = (_, _) async => {'name': 'V-1'};
    await fx.engine.runOnce();
    expect(fx.calls, isEmpty);
    expect((await fx.row('docs__visit', uuid))['server_name'], 'V-1');
  });

  group('failed rows (#164)', () {
    Future<void> failWith(PushError e) async {
      fx.onSend = (_, _, _) async => throw e;
      await save('first');
      await fx.engine.runOnce();
      fx.calls.clear();
      fx.onSend = (_, payload, _) async => store(payload);
      await fx.engine.runOnce();
    }

    test('a connection failure is retried by the next push', () async {
      await failWith(NetworkError(message: 'x'));
      expect(await fx.outboxRows(), isEmpty);
    });

    test('a timeout too', () async {
      await failWith(TimeoutError(message: 'x'));
      expect(await fx.outboxRows(), isEmpty);
    });

    for (final status in [429, 502, 503, 504]) {
      test('an overloaded or restarting server (HTTP $status) too', () async {
        await failWith(ServerRejection(status: status, rawBody: '<html>'));
        expect(await fx.outboxRows(), isEmpty);
      });
    }

    test('a refusal is not', () async {
      await failWith(
        ServerRejection(status: 417, rawBody: '{"exc_type":"ValidationError"}'),
      );
      expect(fx.calls, isEmpty);
      expect((await fx.outboxRows()).single.state, OutboxState.paused);
    });

    test('a row that waited for another record, or for its photo, goes with '
        'the next push', () async {
      await save('first');
      await fx.outbox.markBlocked(
        (await fx.outboxRows()).single.id,
        reason: 'was not there yet',
      );
      await fx.engine.runOnce();
      expect(fx.calls.map((c) => c.$1), ['POST']);
      expect(await fx.outboxRows(), isEmpty);
    });

    test('one with a photo the server refused is not', () async {
      final uuid = await save('first');
      final photos = PendingAttachmentDao(fx.db.rawDatabase);
      await photos.markRejected(
        await photos.enqueue(
          parentDoctype: 'Visit',
          parentUuid: uuid,
          parentFieldname: 'note',
          topParentUuid: uuid,
          topParentDoctype: 'Visit',
          localPath: '/nowhere/a.jpg',
          fileName: 'a.jpg',
        ),
        errorMessage: 'too large',
      );
      final row = (await fx.outboxRows()).single;
      await fx.outbox.markBlocked(row.id, reason: 'too large');
      await fx.outbox.requeueRetryable();
      expect((await fx.outboxRows()).single.state, OutboxState.blocked);
      await fx.engine.runOnce();
      expect(fx.calls, isEmpty);
      expect((await fx.outboxRows()).single.state, OutboxState.blocked);
    });

    test('an unknown error is not', () async {
      await failWith(ServerRejection(status: 500, rawBody: '{}'));
      expect(fx.calls, isEmpty);
      expect((await fx.outboxRows()).single.state, OutboxState.failed);
    });
  });

  group('deleting (#184)', () {
    Future<void> deleteAnswered(ServerRejection answer) async {
      final uuid = await save('first');
      await fx.engine.runOnce();
      await fx.repo.deleteDocument(doctype: 'Visit', mobileUuid: uuid);
      fx.onSend = (_, _, _) async => throw answer;
      await fx.engine.runOnce();
    }

    test('a record the server no longer has is done', () async {
      await deleteAnswered(
        ServerRejection(
          status: 404,
          rawBody: '{"exc_type":"DoesNotExistError"}',
        ),
      );
      expect(await fx.outboxRows(), isEmpty);
      expect(await fx.db.rawDatabase.query('docs__visit'), isEmpty);
    });

    test('a 404 that is not from Frappe stays queued', () async {
      await deleteAnswered(ServerRejection(status: 404, rawBody: '<html>'));
      expect(await fx.outboxRows(), hasLength(1));
    });
  });

  group('deleting a record whose create got no reply', () {
    Future<String> createWithoutReply({required bool arrived}) async {
      fx.onSend = (_, payload, _) async {
        if (arrived) store(payload);
        throw TimeoutError(message: 'no reply');
      };
      final uuid = await save('first');
      await fx.engine.runOnce();
      fx.calls.clear();
      fx.onSend = (_, _, _) async {
        stored = null;
        return {};
      };
      return uuid;
    }

    Future<void> expectGone() async {
      expect(await fx.outboxRows(), isEmpty);
      expect(await fx.db.rawDatabase.query('docs__visit'), isEmpty);
    }

    test('deletes it on the server when it had arrived', () async {
      final uuid = await createWithoutReply(arrived: true);
      await fx.repo.deleteDocument(doctype: 'Visit', mobileUuid: uuid);
      await fx.newEngine().runOnce();

      expect([for (final c in fx.calls) (c.$1, c.$3)], [('DELETE', 'V-1')]);
      expect(stored, isNull);
      await expectGone();
    });

    test('sends nothing when it had not arrived', () async {
      final uuid = await createWithoutReply(arrived: false);
      await fx.repo.deleteDocument(doctype: 'Visit', mobileUuid: uuid);
      await fx.engine.runOnce();

      expect(fx.calls, isEmpty);
      await expectGone();
    });

    test('waits when the server cannot be asked', () async {
      final uuid = await createWithoutReply(arrived: true);
      await fx.repo.deleteDocument(doctype: 'Visit', mobileUuid: uuid);
      final lookup = fx.lookupByUuid;
      fx.lookupByUuid = (_, _) async => throw NetworkError(message: 'offline');
      await fx.engine.runOnce();

      expect(fx.calls, isEmpty);
      final row = (await fx.outboxRows()).single;
      expect(row.operation, OutboxOperation.delete);
      fx.lookupByUuid = lookup;
      await fx.engine.runOnce();
      expect(stored, isNull);
      await expectGone();
    });

    test('works when it is deleted while the create is on its way', () async {
      final reply = Completer<void>();
      fx.onSend = (method, payload, _) async {
        if (method == 'DELETE') {
          stored = null;
          return {};
        }
        await reply.future;
        throw ServerRejection(status: 417, rawBody: '{}');
      };
      final uuid = await save('first');
      final push = fx.engine.runOnce();
      while (fx.calls.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await fx.repo.deleteDocument(doctype: 'Visit', mobileUuid: uuid);
      reply.complete();
      await push;
      await fx.engine.runOnce();

      expect(fx.calls.map((c) => c.$1), ['POST']);
      await expectGone();
    });

    test('a record that was never sent leaves the device at once', () async {
      final uuid = await save('first');
      await fx.repo.deleteDocument(doctype: 'Visit', mobileUuid: uuid);
      await expectGone();
    });
  });
}
