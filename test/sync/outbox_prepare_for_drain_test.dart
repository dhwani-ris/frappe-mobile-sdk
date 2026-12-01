/// SPEC-0030 v1.8.1: `OutboxDao.prepareForDrain` is the ONE ordered set of
/// outbox state moves a drain starts with, so the app can run it before its
/// own pre-dispatch gate and `runOnce` then finds nothing new to release
/// (verify H1: rows released inside runOnce bypassed the app's photo gate).
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/database/daos/outbox_dao.dart';
import 'package:frappe_mobile_sdk/src/database/schema/system_tables.dart';
import 'package:frappe_mobile_sdk/src/models/outbox_row.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late Database db;
  setUp(() async {
    db = await databaseFactory.openDatabase(inMemoryDatabasePath);
    for (final s in systemTablesDDL()) {
      await db.execute(s);
    }
  });
  tearDown(() async => db.close());

  Future<int> row(String uuid, String state,
          {String op = 'INSERT', String? code, String? msg, int at = 1}) =>
      db.insert('outbox', {
        'doctype': 'D',
        'mobile_uuid': uuid,
        'operation': op,
        'state': state,
        'error_code': code,
        'error_message': msg,
        'created_at': at,
      });

  Future<String> stateOf(int id) async =>
      (await db.query('outbox', where: 'id = ?', whereArgs: [id]))
          .single['state'] as String;

  test('SDK_PREPARE_FOR_DRAIN: in-flight, transient-failed and '
      'upstream-blocked rows become pending; a superseded failed row is '
      'deleted; holds and non-transient failures are untouched', () async {
    final inFlight = await row('a', 'in_flight');
    final transient = await row('b', 'failed', code: 'NETWORK');
    final validation = await row('c', 'failed', code: 'VALIDATION');
    final upstream = await row('d', 'blocked',
        msg: 'BlockedByUpstream field=scheme_application target=SA/u1');
    final hold = await row('e', 'blocked', msg: 'attachment_pending');
    final olderFailed = await row('f', 'failed', code: 'NETWORK', at: 1);
    await row('f', 'pending', at: 2);

    await OutboxDao(db).prepareForDrain(maxAutoRetryAttempts: 5);

    expect(await stateOf(inFlight), OutboxState.pending.wireName);
    expect(await stateOf(transient), OutboxState.pending.wireName);
    expect(await stateOf(validation), OutboxState.failed.wireName);
    expect(await stateOf(upstream), OutboxState.pending.wireName);
    expect(await stateOf(hold), OutboxState.blocked.wireName);
    expect(
      await db.query('outbox', where: 'id = ?', whereArgs: [olderFailed]),
      isEmpty,
      reason: 'superseded failed row deleted, not re-queued (no double send)',
    );
  });
}
