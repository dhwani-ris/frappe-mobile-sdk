import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/database/daos/outbox_dao.dart';
import 'package:frappe_mobile_sdk/src/models/doc_field.dart';
import 'package:frappe_mobile_sdk/src/models/doc_type_meta.dart';
import 'package:frappe_mobile_sdk/src/models/outbox_row.dart';
import 'package:frappe_mobile_sdk/src/sync/push_error.dart';
import 'package:frappe_mobile_sdk/src/ui/widgets/sync_error_banner.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'offline_push_fixture.dart';

/// A record that is edited and submitted on the device queues an UPDATE and a
/// SUBMIT. The SUBMIT sends only the name, so if it goes when the UPDATE has
/// not arrived, the server submits its old copy and refuses the edit for good.
void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  final visit = DocTypeMeta(
    name: 'Visit',
    fields: [DocField(fieldname: 'title', fieldtype: 'Data')],
  );

  late OfflinePushFixture fx;
  late Map<String, dynamic> stored;
  late String uuid;
  late String serverName;

  /// Thrown instead of an answer to the next saves. A submit always works.
  PushError? failure;

  Future<void> save(String title, {int docstatus = 0}) => fx.repo.saveDocument(
    doctype: 'Visit',
    data: {'mobile_uuid': uuid, 'title': title, 'docstatus': docstatus},
  );

  List<String> sent() => [for (final c in fx.calls) c.$1];

  setUp(() async {
    fx = await OfflinePushFixture.create([visit]);
    stored = {};
    serverName = 'V-1';
    failure = null;
    fx.fetch = (_, _) async => {...stored};
    fx.onSend = (method, payload, _) async {
      if (method == 'PUT' && failure != null) throw failure!;
      stored.addAll({
        ...payload,
        'name': serverName,
        if (method == 'SUBMIT') 'docstatus': 1,
        if (method == 'CANCEL') 'docstatus': 2,
        'modified': '2026-01-01 00:00:${fx.calls.length + 10}',
      });
      return {...stored};
    };
    // On the server already, so that the edit goes out as an UPDATE.
    uuid = await fx.repo.saveDocument(
      doctype: 'Visit',
      data: {'title': 'first'},
    );
    await fx.engine.runOnce();
    fx.calls.clear();
  });

  for (final (operation, docstatus) in [('SUBMIT', 1), ('CANCEL', 2)]) {
    test('$operation waits when the edit before it could not be sent, '
        'and follows it in the next push', () async {
      failure = NetworkError(message: 'connection dropped');
      await save('second', docstatus: docstatus);
      await fx.engine.runOnce();

      expect(sent(), everyElement('PUT'));
      expect(stored['docstatus'], isNot(docstatus));
      expect(
        [for (final r in await fx.outboxRows()) r.state],
        [OutboxState.failed, OutboxState.blocked],
      );
      expect((await fx.row('docs__visit', uuid))['sync_status'], 'dirty');

      failure = null;
      fx.calls.clear();
      await fx.engine.runOnce();

      expect(sent(), ['PUT', operation]);
      expect(stored['title'], 'second');
      expect(stored['docstatus'], docstatus);
      expect(await fx.outboxRows(), isEmpty);
      expect((await fx.row('docs__visit', uuid))['sync_status'], 'synced');
    });
  }

  test('a submit waits while the edit before it is in conflict', () async {
    failure = TimestampMismatchError();
    await save('second', docstatus: 1);
    await fx.engine.runOnce();
    await fx.engine.runOnce();

    expect(sent(), everyElement('PUT'));
    expect(
      [for (final r in await fx.outboxRows()) r.state],
      [OutboxState.conflict, OutboxState.blocked],
    );
  });

  test('a delete still goes when the edit before it could not', () async {
    failure = NetworkError(message: 'connection dropped');
    await save('second');
    await fx.outbox.insertPending(
      doctype: 'Visit',
      mobileUuid: uuid,
      operation: OutboxOperation.delete,
      createdAt: DateTime.now().toUtc().add(const Duration(milliseconds: 1)),
    );
    await fx.engine.runOnce();

    expect(sent().last, 'DELETE');
  });

  test(
    'a record deleted while its submit waits is not submitted first',
    () async {
      failure = ServerRejection(status: 417, rawBody: '{}');
      await save('second', docstatus: 1);
      await fx.engine.runOnce();
      fx.calls.clear();
      final db = fx.db.rawDatabase;
      await db.transaction(
        (txn) => OutboxDao(txn).recordSave(
          doctype: 'Visit',
          mobileUuid: uuid,
          operation: OutboxOperation.delete,
        ),
      );
      await fx.engine.runOnce();

      // The server would submit its old copy and then refuse the delete.
      expect(sent(), ['DELETE']);
    },
  );

  test('a record deleted while the save before its submit is on its way is '
      'not submitted', () async {
    await save('second', docstatus: 1);
    final answer = fx.onSend;
    fx.onSend = (method, payload, name) async {
      if (method == 'PUT') {
        await fx.repo.deleteDocument(doctype: 'Visit', mobileUuid: uuid);
      }
      return answer(method, payload, name);
    };
    await fx.engine.runOnce();
    await fx.engine.runOnce();

    expect(sent(), ['PUT', 'DELETE']);
  });

  test('a waiting submit goes by itself after an app restart', () async {
    failure = NetworkError(message: 'connection dropped');
    await save('second', docstatus: 1);
    await fx.engine.runOnce();
    expect(sent(), everyElement('PUT'));

    failure = null;
    fx.calls.clear();
    await fx.newEngine().runOnce();

    expect(sent(), ['PUT', 'SUBMIT']);
    expect(stored['title'], 'second');
    expect(await fx.outboxRows(), isEmpty);
  });

  test('a submit goes after a create whose reply was lost', () async {
    fx.lookupByUuid = (_, uuid) async =>
        stored['mobile_uuid'] == uuid ? {'name': serverName} : null;
    final answer = fx.onSend;
    fx.onSend = (method, payload, name) async {
      await answer(method, payload, name);
      throw TimeoutError(message: 'no reply');
    };
    stored.clear();
    serverName = 'V-2';
    uuid = await fx.repo.saveDocument(
      doctype: 'Visit',
      data: {'title': 'created offline', 'docstatus': 1},
    );
    await fx.engine.runOnce();
    expect(sent(), everyElement('POST'));

    fx.onSend = answer;
    fx.calls.clear();
    await fx.newEngine().runOnce();

    expect(sent(), ['SUBMIT']);
    expect(fx.calls.single.$3, 'V-2');
    expect(await fx.outboxRows(), isEmpty);
    expect((await fx.row('docs__visit', uuid))['sync_status'], 'synced');
  });

  test('a submit waits for the correction made after a lost reply', () async {
    fx.lookupByUuid = (_, uuid) async =>
        stored['mobile_uuid'] == uuid ? {'name': serverName} : null;
    final answer = fx.onSend;
    fx.onSend = (method, payload, name) async {
      await answer(method, payload, name);
      throw TimeoutError(message: 'no reply');
    };
    stored.clear();
    serverName = 'V-2';
    uuid = await fx.repo.saveDocument(
      doctype: 'Visit',
      data: {'title': 'typo'},
    );
    await fx.engine.runOnce();

    // The create is found on the server, but the correction does not arrive.
    fx.onSend = answer;
    fx.calls.clear();
    failure = NetworkError(message: 'connection dropped');
    await save('corrected', docstatus: 1);
    await fx.engine.runOnce();
    expect(sent(), everyElement('PUT'));
    expect(stored['title'], 'typo');

    failure = null;
    fx.calls.clear();
    await fx.engine.runOnce();
    expect(sent(), ['PUT', 'SUBMIT']);
    expect(stored['title'], 'corrected');
    expect(await fx.outboxRows(), isEmpty);
  });

  test('a submit waits while the edit before it is refused, and goes once '
      'after the corrected save', () async {
    failure = ServerRejection(
      status: 417,
      rawBody: '{"exc_type": "ValidationError", "message": "Title is wrong"}',
    );
    await save('wrong', docstatus: 1);
    await fx.engine.runOnce();
    await fx.engine.runOnce();

    expect(sent(), ['PUT']);
    expect(stored['title'], 'first');
    final shown = await fx.repo.getSyncErrorsForDoc(
      doctype: 'Visit',
      mobileUuid: uuid,
    );
    expect(
      humanizeOutboxError(shown.first).headline,
      contains('Title is wrong'),
    );
    expect(
      humanizeOutboxError(shown.last).headline,
      'the last changes to this document have not reached the server',
    );

    failure = null;
    fx.calls.clear();
    await save('right', docstatus: 1);
    await fx.engine.runOnce();

    expect(sent(), ['PUT', 'SUBMIT']);
    expect(stored['title'], 'right');
    expect(await fx.outboxRows(), isEmpty);
  });
}
