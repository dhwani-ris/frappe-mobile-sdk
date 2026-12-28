import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/models/doc_field.dart';
import 'package:frappe_mobile_sdk/src/models/doc_type_meta.dart';
import 'package:frappe_mobile_sdk/src/models/offline_mode.dart';
import 'package:frappe_mobile_sdk/src/models/outbox_row.dart';
import 'package:frappe_mobile_sdk/src/services/local_writer.dart';
import 'package:frappe_mobile_sdk/src/services/offline_repository.dart';
import 'package:frappe_mobile_sdk/src/sync/response_writeback.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../sync/offline_push_fixture.dart';

/// Stores the server's reply to a push at the last moment before the save
/// writes: [currentSessionUserId] is read between its read and its write.
class _PushFinishesDuringSave extends LocalWriter {
  _PushFinishesDuringSave(super.db, super.metaResolver, this.finish);

  Future<void> Function()? finish;
  Future<void>? done;

  @override
  String? get currentSessionUserId {
    done ??= finish?.call();
    return super.currentSessionUserId;
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  final meta = DocTypeMeta(
    name: 'Visit',
    fields: [DocField(fieldname: 'title', fieldtype: 'Data')],
  );
  const uuid = '7b0a4c1e-6f0e-4f57-9a53-1c2d3e4f5a6b';

  test('a push that finishes while the user saves is not undone', () async {
    final fx = await OfflinePushFixture.create([meta]);
    addTearDown(fx.db.close);
    await fx.repo.saveDocument(
      doctype: 'Visit',
      data: const {'mobile_uuid': uuid, 'title': 'one'},
    );
    final create = (await fx.outboxRows()).single;
    await fx.outbox.markInFlight(create.id);

    final writer = _PushFinishesDuringSave(
      fx.db.rawDatabase,
      (_) async => meta,
      () => ResponseWriteback.apply(
        db: fx.db.rawDatabase,
        row: create,
        parentTable: 'docs__visit',
        childTablesByFieldname: const {},
        response: const {'name': 'V-1', 'modified': '2026-01-01 00:00:00'},
        sent: const {'title': 'one'},
      ),
    );
    final repo = OfflineRepository(
      fx.db,
      localWriter: writer,
      offlineMode: const OfflineMode(enabled: true, isPersisted: true),
      metaFetcher: (_) async => meta,
    );
    await repo.ensureSchemaForClosure(
      metas: {'Visit': meta},
      childDoctypes: const {},
    );
    await repo.saveDocument(
      doctype: 'Visit',
      data: const {'mobile_uuid': uuid, 'title': 'two'},
    );
    await writer.done;

    final row = await fx.row('docs__visit', uuid);
    expect((row['server_name'], row['title']), ('V-1', 'two'));
    // As a create, the edit would make a second document.
    expect(
      [for (final r in await fx.outboxRows()) r.operation.wireName],
      ['UPDATE'],
    );
  });
}
