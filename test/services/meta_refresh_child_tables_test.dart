import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/api/client.dart';
import 'package:frappe_mobile_sdk/src/database/app_database.dart';
import 'package:frappe_mobile_sdk/src/database/entities/doctype_meta_entity.dart';
import 'package:frappe_mobile_sdk/src/models/doc_type_meta.dart';
import 'package:frappe_mobile_sdk/src/models/offline_mode.dart';
import 'package:frappe_mobile_sdk/src/services/local_writer.dart';
import 'package:frappe_mobile_sdk/src/services/meta_service.dart';
import 'package:frappe_mobile_sdk/src/services/offline_repository.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Map<String, dynamic> _f(String name, [String type = 'Data', String? options]) =>
    {'fieldname': name, 'fieldtype': type, 'label': name, 'options': ?options};

Map<String, dynamic> _meta(
  String name,
  List<Map<String, dynamic>> fields, {
  bool isTable = false,
  String modified = '2026-01-01 00:00:00',
}) => {
  'name': name,
  'modified': modified,
  if (isTable) 'istable': 1,
  'fields': fields,
};

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase db;
  late MetaService meta;

  /// What `getdoctype` answers per doctype: the doctype itself, then the
  /// doctype of each of its Table fields, as Frappe's `get_meta_bundle` does.
  late Map<String, List<Map<String, dynamic>>> bundles;
  late List<Map<String, dynamic>> configuration;
  late List<String> fetched;

  setUp(() async {
    db = await AppDatabase.inMemoryDatabase();
    bundles = {};
    configuration = [];
    fetched = [];
    final server = MockClient((req) async {
      if (req.url.path.endsWith('mobile_auth.configuration')) {
        return http.Response(jsonEncode({'data': configuration}), 200);
      }
      final doctype = req.url.queryParameters['doctype'];
      fetched.add('$doctype');
      final docs = bundles[doctype];
      if (docs == null) return http.Response('{}', 404);
      return http.Response(jsonEncode({'docs': docs}), 200);
    });
    meta = MetaService(
      FrappeClient('https://example.test', httpClient: server),
      db,
    );
  });

  Future<void> storeMeta(
    Map<String, dynamic> json, {
    bool isMobileForm = false,
    String? stamp,
  }) => db.doctypeMetaDao.insertDoctypeMeta(
    DoctypeMetaEntity(
      doctype: json['name'] as String,
      modified: json['modified'] as String?,
      serverModifiedAt: stamp,
      isMobileForm: isMobileForm,
      metaJson: jsonEncode(json),
    ),
  );

  Future<Set<String>> columnsOf(String table) async => {
    for (final r in await db.rawDatabase.rawQuery('PRAGMA table_info($table)'))
      r['name'] as String,
  };

  Future<List<String?>> storedFieldsOf(String doctype) async => [
    for (final f in (await meta.getMeta(doctype)).fields) f.fieldname,
  ];

  group('ensureUpToDate with its default fetcher (#146)', () {
    test('adds the column for a field the server added', () async {
      bundles['Visit'] = [
        _meta('Visit', [_f('title'), _f('new_field')]),
      ];
      await storeMeta(_meta('Visit', [_f('title')]));
      await db.doctypeMetaDao.setTableName('Visit', 'docs__visit');
      await db.doctypeMetaDao.setMetaWatermark('Visit', 'mark-old');
      await db.rawDatabase.execute(
        'CREATE TABLE docs__visit (mobile_uuid TEXT PRIMARY KEY, title TEXT)',
      );

      final result = await meta.ensureUpToDate([
        'Visit',
      ], watermarkFetcher: (_) async => 'mark-new');

      expect(result.updated, ['Visit']);
      expect(await columnsOf('docs__visit'), contains('new_field'));
    });

    test('a failed column change is reported and tried again', () async {
      bundles['Visit'] = [
        _meta('Visit', [_f('title'), _f('new_field')]),
      ];
      await storeMeta(_meta('Visit', [_f('title')]));
      // The table does not exist, so the ALTER fails.
      await db.doctypeMetaDao.setTableName('Visit', 'docs__missing');
      await db.doctypeMetaDao.setMetaWatermark('Visit', 'mark-old');

      Future<MetaUpdateResult> run() => meta.ensureUpToDate([
        'Visit',
      ], watermarkFetcher: (_) async => 'mark-new');

      expect((await run()).failed.keys, ['Visit']);
      expect(await db.doctypeMetaDao.getMetaWatermark('Visit'), 'mark-old');

      await db.rawDatabase.execute(
        'CREATE TABLE docs__missing (mobile_uuid TEXT PRIMARY KEY, title TEXT)',
      );
      expect((await run()).updated, ['Visit']);
      expect(await columnsOf('docs__missing'), contains('new_field'));
    });

    test('getMeta returns the new fields after a host fetcher ran', () async {
      await storeMeta(_meta('Visit', [_f('title')]));
      expect(await storedFieldsOf('Visit'), ['title']); // now cached

      await meta.ensureUpToDate(
        ['Visit'],
        watermarkFetcher: (_) async => 'mark-new',
        metaFetcher: (_) async =>
            DocTypeMeta.fromJson(_meta('Visit', [_f('title'), _f('added')])),
      );

      expect(await storedFieldsOf('Visit'), ['title', 'added']);
    });
  });

  group('child tables are refreshed with their form (#181)', () {
    final visitOld = _meta('Visit', [_f('rows', 'Table', 'Visit Row')]);
    final rowOld = _meta('Visit Row', [_f('item')], isTable: true);
    final rowNew = _meta('Visit Row', [
      _f('item'),
      _f('remark'),
    ], isTable: true);

    Map<String, dynamic> form(String stamp, [String doctype = 'Visit']) => {
      'mobile_workspace_item': doctype,
      'doctype_meta_modified_at': stamp,
    };

    test('a moved form stamp stores the new child meta too', () async {
      await storeMeta(
        visitOld,
        isMobileForm: true,
        stamp: '2026-01-01 00:00:00',
      );
      await storeMeta(rowOld);
      await db.doctypeMetaDao.markChildTable('Visit Row', true);
      expect(await storedFieldsOf('Visit Row'), ['item']); // now cached
      bundles['Visit'] = [visitOld, rowNew];
      configuration = [form('2026-01-02 00:00:00')];

      await meta.resyncMobileConfiguration();

      expect(await storedFieldsOf('Visit Row'), ['item', 'remark']);
      expect(fetched, ['Visit'], reason: 'one request serves both');
    });

    test('an install with a child meta from an older SDK heals once, '
        'without a stamp change', () async {
      await storeMeta(
        visitOld,
        isMobileForm: true,
        stamp: '2026-01-01 00:00:00',
      );
      await storeMeta(rowOld); // fetched on its own, never marked
      bundles['Visit'] = [visitOld, rowNew];
      configuration = [form('2026-01-01 00:00:00')];

      await meta.resyncMobileConfiguration();
      expect(await storedFieldsOf('Visit Row'), ['item', 'remark']);
      expect(fetched, ['Visit']);

      await meta.resyncMobileConfiguration();
      expect(fetched, ['Visit'], reason: 'nothing moved: nothing fetched');
    });

    test(
      'a child listed as a form of its own keeps its row settings',
      () async {
        await storeMeta(
          visitOld,
          isMobileForm: true,
          stamp: '2026-01-01 00:00:00',
        );
        await storeMeta(
          rowOld,
          isMobileForm: true,
          stamp: '2025-01-01 00:00:00',
        );
        bundles['Visit'] = [visitOld, rowNew];

        await meta.fetchAndStoreInDb('Visit');

        final row = await db.doctypeMetaDao.findByDoctype('Visit Row');
        expect(row!.isMobileForm, isTrue);
        expect(row.serverModifiedAt, '2025-01-01 00:00:00');
      },
    );

    test('a server that sends only the form leaves the child meta alone, and '
        'the form is not fetched on every sync', () async {
      await storeMeta(
        visitOld,
        isMobileForm: true,
        stamp: '2026-01-01 00:00:00',
      );
      await storeMeta(rowOld);
      bundles['Visit'] = [visitOld];
      configuration = [form('2026-01-01 00:00:00')];

      await meta.resyncMobileConfiguration();
      await meta.resyncMobileConfiguration();

      expect(await storedFieldsOf('Visit Row'), ['item']);
      expect(fetched.length, lessThanOrEqualTo(1));
    });

    test('a value in the new child field survives an offline save', () async {
      await storeMeta(
        visitOld,
        isMobileForm: true,
        stamp: '2026-01-01 00:00:00',
      );
      await storeMeta(rowOld);
      final repo = OfflineRepository(
        db,
        localWriter: LocalWriter(db.rawDatabase, meta.getMeta),
        offlineMode: const OfflineMode(enabled: true, isPersisted: true),
        metaFetcher: meta.getMeta,
      );
      meta.onMetaRefreshed = repo.invalidateMetaCacheFor;
      await repo.ensureSchemaForClosure(
        metas: {
          'Visit': DocTypeMeta.fromJson(visitOld),
          'Visit Row': DocTypeMeta.fromJson(rowOld),
        },
        childDoctypes: {'Visit Row'},
      );
      bundles['Visit'] = [visitOld, rowNew];
      configuration = [form('2026-01-02 00:00:00')];
      await meta.resyncMobileConfiguration();

      await repo.saveDocument(
        doctype: 'Visit',
        data: {
          'rows': [
            {'item': 'A', 'remark': 'typed offline'},
          ],
        },
      );

      final rows = await db.rawDatabase.query('docs__visit_row');
      expect(rows.single['remark'], 'typed offline');
    });

    test('an existing child table gets the new columns when the schema is '
        'set up again, and no parent columns', () async {
      // A new repository each time, as after an app restart.
      Future<void> setUpSchema(Map<String, dynamic> row) =>
          OfflineRepository(
            db,
            metaFetcher: meta.getMeta,
          ).ensureSchemaForClosure(
            metas: {
              'Visit': DocTypeMeta.fromJson(visitOld),
              'Visit Row': DocTypeMeta.fromJson(row),
            },
            childDoctypes: {'Visit Row'},
          );
      await setUpSchema(rowOld);
      final before = await columnsOf('docs__visit_row');

      await setUpSchema(
        _meta('Visit Row', [
          _f('item'),
          _f('remark'),
          _f('place', 'Link', 'Place'),
        ], isTable: true),
      );

      expect((await columnsOf('docs__visit_row')).difference(before), {
        'remark',
        'place',
        'place__is_local',
      });
    });

    test('a child table that is pulled on its own gets no parent '
        'columns', () async {
      final repo = OfflineRepository(db, metaFetcher: meta.getMeta);
      await repo.ensureSchemaForClosure(
        metas: {
          'Visit': DocTypeMeta.fromJson(visitOld),
          'Visit Row': DocTypeMeta.fromJson(rowOld),
        },
        childDoctypes: {'Visit Row'},
      );
      final before = await columnsOf('docs__visit_row');

      await repo.reconcileParentTableForMeta(
        'Visit Row',
        'docs__visit_row',
        DocTypeMeta.fromJson(rowNew),
      );

      expect((await columnsOf('docs__visit_row')).difference(before), {
        'remark',
      });
    });

    test('a child refreshed without its form is used by the next pull of the '
        'form', () async {
      final repo = OfflineRepository(db, metaFetcher: meta.getMeta);
      meta.onMetaRefreshed = repo.invalidateMetaCacheFor;
      await storeMeta(visitOld, isMobileForm: true);
      await storeMeta(rowOld);
      await repo.ensureSchemaForClosure(
        metas: {
          'Visit': DocTypeMeta.fromJson(visitOld),
          'Visit Row': DocTypeMeta.fromJson(rowOld),
        },
        childDoctypes: {'Visit Row'},
      );
      bundles['Visit Row'] = [rowNew];
      await meta.fetchAndStoreInDb('Visit Row');

      await repo.applyServerDocument(
        doctype: 'Visit',
        serverName: 'V-1',
        data: {
          'name': 'V-1',
          'modified': '2026-01-03 00:00:00',
          'rows': [
            {'name': 'r1', 'idx': 1, 'item': 'A', 'remark': 'from server'},
          ],
        },
      );

      final rows = await db.rawDatabase.query('docs__visit_row');
      expect(rows.single['remark'], 'from server');
    });

    test('a pulled value in the new child field is stored', () async {
      await storeMeta(
        visitOld,
        isMobileForm: true,
        stamp: '2026-01-01 00:00:00',
      );
      await storeMeta(rowOld);
      final repo = OfflineRepository(
        db,
        offlineMode: const OfflineMode(enabled: true, isPersisted: true),
        metaFetcher: meta.getMeta,
      );
      meta.onMetaRefreshed = repo.invalidateMetaCacheFor;
      await repo.ensureSchemaForClosure(
        metas: {
          'Visit': DocTypeMeta.fromJson(visitOld),
          'Visit Row': DocTypeMeta.fromJson(rowOld),
        },
        childDoctypes: {'Visit Row'},
      );
      bundles['Visit'] = [visitOld, rowNew];
      configuration = [form('2026-01-02 00:00:00')];
      await meta.resyncMobileConfiguration();

      await repo.applyServerDocument(
        doctype: 'Visit',
        serverName: 'V-1',
        data: {
          'name': 'V-1',
          'modified': '2026-01-03 00:00:00',
          'rows': [
            {'name': 'r1', 'idx': 1, 'item': 'A', 'remark': 'from server'},
          ],
        },
      );

      final rows = await db.rawDatabase.query('docs__visit_row');
      expect(rows.single['remark'], 'from server');
    });
  });
}
