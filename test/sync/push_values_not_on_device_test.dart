import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/models/doc_field.dart';
import 'package:frappe_mobile_sdk/src/models/doc_type_meta.dart';
import 'package:frappe_mobile_sdk/src/sync/push_error.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'offline_push_fixture.dart';

/// #175: a value the device never had must not reach the server as an empty
/// one. It happens to every record pulled before a field was added, because
/// adding a field does not change `modified`, so the record is not pulled again.
void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  final visit = DocTypeMeta(
    name: 'Visit',
    fields: [
      DocField(fieldname: 'title', fieldtype: 'Data'),
      DocField(fieldname: 'region', fieldtype: 'Data'),
      DocField(fieldname: 'due', fieldtype: 'Date'),
      DocField(fieldname: 'active', fieldtype: 'Check'),
      DocField(fieldname: 'visits', fieldtype: 'Int'),
      DocField(fieldname: 'rows', fieldtype: 'Table', options: 'Visit Row'),
    ],
  );
  final visitRow = DocTypeMeta(
    name: 'Visit Row',
    isTable: true,
    fields: [DocField(fieldname: 'item', fieldtype: 'Data')],
  );

  late OfflinePushFixture fx;
  late String uuid;

  setUp(() async {
    fx = await OfflinePushFixture.create([visit, visitRow]);
    fx.onSend = (_, payload, _) async => {
      ...payload,
      'name': 'V-1',
      'modified': '2026-01-02 00:00:00',
    };
  });

  Future<void> pulled(Map<String, dynamic> fields) async {
    await fx.repo.applyServerDocument(
      doctype: 'Visit',
      serverName: 'V-1',
      data: {'name': 'V-1', 'modified': '2026-01-01 00:00:00', ...fields},
    );
    uuid =
        (await fx.db.rawDatabase.query('docs__visit')).single['mobile_uuid']
            as String;
  }

  /// Saves the way a form does: every field, empty where it holds no value.
  Future<void> save(Map<String, dynamic> values) async {
    await fx.repo.saveDocument(
      doctype: 'Visit',
      data: {
        'mobile_uuid': uuid,
        'title': '',
        'region': '',
        'due': null,
        'active': 0,
        'visits': '',
        'rows': const <dynamic>[],
        ...values,
      },
    );
  }

  Future<Map<String, Object?>> saveAndPush(Map<String, dynamic> values) async {
    await save(values);
    await fx.engine.runOnce();
    return fx.calls.last.$2;
  }

  test('fields and tables the pulled copy lacked are not sent', () async {
    await pulled({'title': 'T'});
    final sent = await saveAndPush({'title': 'T2'});

    expect(sent['title'], 'T2');
    for (final key in ['region', 'due', 'active', 'visits', 'rows']) {
      expect(sent.keys, isNot(contains(key)));
    }
  });

  test('a value the user typed into such a field is sent', () async {
    await pulled({'title': 'T'});
    final sent = await saveAndPush({
      'region': 'North',
      'due': '2026-02-01',
      'active': 1,
      'visits': 0,
      'rows': [
        {'item': 'A'},
      ],
    });

    expect(sent['region'], 'North');
    expect(sent['due'], '2026-02-01');
    expect(sent['active'], 1);
    expect(sent['visits'], 0);
    expect(sent['rows'], hasLength(1));
  });

  test('a value or row the user removed is still sent as empty', () async {
    await pulled({
      'title': 'T',
      'region': 'North',
      'due': '2026-02-01',
      'active': 1,
      'visits': 3,
      'rows': [
        {'name': 'r1', 'item': 'A'},
      ],
    });
    final sent = await saveAndPush({'title': 'T'});

    expect(sent, containsPair('region', ''));
    expect(sent, containsPair('due', null));
    expect(sent, containsPair('active', 0));
    expect(sent.keys, contains('visits'));
    expect(sent['visits'], isNull);
    expect(sent['rows'], isEmpty);
    expect(sent.keys, contains('rows'));
  });

  group('fields and tables the pulled copy lacked stay unsent', () {
    void expectUnsent() {
      final sent = fx.calls.last.$2;
      for (final key in ['region', 'due', 'active', 'visits', 'rows']) {
        expect(sent.keys, isNot(contains(key)));
      }
    }

    test('when the reply to the first try is lost', () async {
      await pulled({'title': 'T'});
      final reply = fx.onSend;
      fx.onSend = (_, _, _) async => throw NetworkError(message: 'lost');
      await saveAndPush({'title': 'T2'});
      fx.onSend = reply;
      await fx.engine.runOnce();

      expect(fx.calls.last.$2['title'], 'T2');
      expectUnsent();
    });

    test('when the user saves again while it is sent', () async {
      await pulled({'title': 'T'});
      final reply = fx.onSend;
      var first = true;
      fx.onSend = (method, payload, name) async {
        if (first) {
          first = false;
          await save({'title': 'T3'});
        }
        return reply(method, payload, name);
      };
      await saveAndPush({'title': 'T2'});
      await fx.engine.runOnce();

      expect([for (final c in fx.calls) c.$2['title']], ['T2', 'T3']);
      expectUnsent();
    });
  });

  test('a create still sends every field', () async {
    uuid = 'b3b2f7a0-1c1d-4f7e-9d5a-0a4b6c8d9e01';
    final sent = await saveAndPush({'title': 'New'});

    expect(fx.calls.single.$1, 'POST');
    expect(sent.keys, containsAll(['region', 'due', 'active', 'rows']));
  });
}
