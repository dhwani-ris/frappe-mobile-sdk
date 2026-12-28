import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/api/create_idempotency.dart';
import 'package:frappe_mobile_sdk/src/models/doc_field.dart';
import 'package:frappe_mobile_sdk/src/models/doc_type_meta.dart';
import 'package:frappe_mobile_sdk/src/models/outbox_row.dart';
import 'package:frappe_mobile_sdk/src/sync/push_error.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'offline_push_fixture.dart';

/// A new document is saved again after its first version may have reached the
/// server. The second version must arrive too.
void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late OfflinePushFixture fx;

  setUp(() async {
    fx = await OfflinePushFixture.create([
      DocTypeMeta(
        name: 'Customer',
        fields: [
          DocField(
            fieldname: 'customer_name',
            fieldtype: 'Data',
            label: 'Name',
          ),
        ],
      ),
    ]);
  });

  Future<void> save(String name) => fx.repo.saveDocument(
    doctype: 'Customer',
    data: {'mobile_uuid': 'u', 'customer_name': name},
  );

  List<(String, Object?, String?)> sent() => [
    for (final (method, payload, serverName) in fx.calls)
      (method, payload['customer_name'], serverName),
  ];

  Future<void> expectSynced(String name) async {
    expect(await fx.outboxRows(), isEmpty);
    final local = await fx.row('docs__customer', 'u');
    expect(local['customer_name'], name);
    expect(local['sync_status'], 'synced');
  }

  test(
    'saved again while the create was in flight: sent as an update',
    () async {
      final arrived = Completer<void>();
      final answer = Completer<void>();
      fx.onSend = (method, _, _) async {
        if (method == 'POST') {
          arrived.complete();
          await answer.future;
        }
        return {'name': 'CUST-1', 'modified': '2026-01-01 00:00:00'};
      };

      await save('first');
      final running = fx.engine.runOnce();
      await arrived.future;
      await save('second');
      answer.complete();
      await running;
      expect((await fx.outboxRows()).single.operation, OutboxOperation.update);
      await fx.engine.runOnce();

      expect(sent(), [('POST', 'first', null), ('PUT', 'second', 'CUST-1')]);
      await expectSynced('second');
    },
  );

  test('an edit taken back while it is on its way is taken back on the server '
      'too, also when someone else saved the record there', () async {
    final stored = <String, Object?>{};
    Future<void> Function()? whileSending;
    fx.fetch = (_, _) async => {...stored};
    fx.onSend = (method, payload, _) async {
      if (method == 'PUT' && payload['modified'] != stored['modified']) {
        throw TimestampMismatchError();
      }
      stored.addAll({
        ...payload,
        'name': 'CUST-1',
        'modified': '2026-01-01 00:00:0${fx.calls.length}',
      });
      final answer = {...stored};
      await whileSending?.call();
      return answer;
    };
    await save('first');
    await fx.engine.runOnce();

    await save('second');
    whileSending = () async {
      whileSending = null;
      await save('first');
      stored['modified'] = '2026-01-02 00:00:00';
    };
    await fx.engine.runOnce();
    expect(stored['customer_name'], 'second');
    await fx.engine.runOnce();

    expect(stored['customer_name'], 'first');
    await expectSynced('first');
  });

  test('saved again after the answer was lost: the edit follows', () async {
    final saved = {
      'name': 'CUST-1',
      'customer_name': 'first',
      'modified': '2026-01-01 00:00:00',
    };
    // The document can be found by its uuid only after the second create.
    fx.fetch = (_, _) async => {...saved};
    fx.onSend = (_, _, _) async => throw NetworkError(message: 'answer lost');
    await save('first');
    await fx.engine.runOnce();
    final attempts = fx.calls.length;

    await save('second');
    fx.onSend = (method, _, _) async =>
        method == 'POST' ? asResolvedExisting(saved) : {...saved};
    await fx.engine.runOnce();
    await fx.engine.runOnce();

    expect(sent().skip(attempts), [
      ('POST', 'second', null),
      ('PUT', 'second', 'CUST-1'),
    ]);
    await expectSynced('second');
  });

  test('not edited since the lost answer: nothing is sent twice', () async {
    fx.onSend = (_, _, _) async => throw NetworkError(message: 'answer lost');
    await save('first');
    await fx.engine.runOnce();
    final attempts = fx.calls.length;

    fx.onSend = (_, _, _) async =>
        asResolvedExisting({'name': 'CUST-1', 'modified': '2026-01-01'});
    await fx.engine.runOnce();
    await fx.engine.runOnce();

    expect(sent().skip(attempts).map((c) => c.$1), ['POST']);
    await expectSynced('first');
  });

  test(
    'corrected after a refusal: one create, and no update after it',
    () async {
      fx.onSend = (_, _, _) async =>
          throw ServerRejection(status: 417, rawBody: 'no');
      await save('first');
      await fx.engine.runOnce();

      await save('second');
      fx.onSend = (_, _, _) async => {
        'name': 'CUST-1',
        'modified': '2026-01-01 00:00:00',
      };
      await fx.engine.runOnce();
      await fx.engine.runOnce();

      expect(sent().map((c) => c.$1), [
        'POST',
        'POST',
      ], reason: 'a user may create and not write');
      await expectSynced('second');
    },
  );
}
