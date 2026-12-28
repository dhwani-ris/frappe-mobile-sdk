// What FormScreen does with the server's reply to a workflow action.
//
// `frappe.model.workflow.apply_workflow` saves the document and returns it.
// Over HTTP every return value sits in `{"message": ...}`. It returns nothing
// when the submit was queued as a background job.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/frappe_mobile_sdk.dart';
import 'package:frappe_mobile_sdk/src/models/outbox_row.dart';
import 'package:frappe_mobile_sdk/src/services/local_writer.dart';
import 'package:frappe_mobile_sdk/src/sync/push_error.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../sync/offline_push_fixture.dart';

final _meta = DocTypeMeta(
  name: 'Visit',
  fields: [
    DocField(fieldname: 'title', fieldtype: 'Data', label: 'Title'),
    DocField(fieldname: 'notes', fieldtype: 'Data', label: 'Notes'),
    DocField(fieldname: 'closed', fieldtype: 'Check', label: 'Closed'),
    // Not shown while `closed` is off, so the form does not submit it.
    DocField(
      fieldname: 'approver',
      fieldtype: 'Data',
      label: 'Approver',
      dependsOn: 'closed',
    ),
    // As Frappe adds it for a workflow.
    DocField(fieldname: 'workflow_state', fieldtype: 'Data', hidden: true),
  ],
  metaData: {
    'name': 'Visit',
    '__workflow_docs': [
      {'workflow_state_field': 'workflow_state', 'states': <Object>[]},
    ],
  },
);

const _uuid = '7b0a4c1e-6f0e-4f57-9a53-1c2d3e4f5a6b';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late OfflinePushFixture fx;

  /// The document as the server has it.
  late Map<String, dynamic> stored;

  /// Writes that reached the server over HTTP, as `METHOD body`.
  late List<(String, Map<String, dynamic>)> writes;

  /// Builds the reply to `apply_workflow` from the saved document.
  late Object? Function(Map<String, dynamic> doc) reply;
  late int docstatusAfter;

  /// A field that the server changes with the action.
  late String notesAfter;
  late FrappeClient client;

  setUp(() async {
    stored = {
      'doctype': 'Visit',
      'name': 'V-1',
      'mobile_uuid': _uuid,
      'docstatus': 0,
      'modified': '2026-01-01 10:00:00.000000',
      'title': 'first',
      'notes': 'kept',
      'closed': 0,
      'approver': 'before',
      'workflow_state': 'Draft',
    };
    writes = [];
    docstatusAfter = 0;
    notesAfter = 'kept';
    reply = (doc) => {'message': doc};
    fx = await OfflinePushFixture.create([_meta]);
    fx.fetch = (_, _) async => {...stored};
    fx.onSend = (method, payload, _) async {
      if (payload['modified'] != stored['modified']) {
        throw TimestampMismatchError();
      }
      stored = {
        ...stored,
        ...payload,
        'modified': '2026-01-01 12:00:00.000000',
      };
      return {...stored};
    };
    await fx.repo.applyServerDocument(
      doctype: 'Visit',
      serverName: 'V-1',
      data: {...stored},
    );
    client = FrappeClient(
      'http://localhost',
      httpClient: MockClient((req) async {
        http.Response ok(Object? body) => http.Response(
          jsonEncode(body),
          200,
          headers: const {'content-type': 'application/json'},
        );
        final body = req.body.isEmpty
            ? <String, dynamic>{}
            : jsonDecode(req.body) as Map<String, dynamic>;
        final path = req.url.path;
        if (path.endsWith('get_transitions')) {
          return ok({
            'message': [
              {'action': 'Approve', 'state': 'Draft', 'next_state': 'Approved'},
            ],
          });
        }
        if (path.endsWith('apply_workflow')) {
          stored = {
            ...stored,
            'workflow_state': 'Approved',
            'notes': notesAfter,
            // As the "Update Field" of a workflow state does.
            'approver': 'after',
            'docstatus': docstatusAfter,
            'modified': '2026-01-01 11:00:00.000000',
          };
          return ok(reply({...stored}));
        }
        writes.add((req.method, body));
        stored = {...stored, ...body, 'modified': '2026-01-01 12:00:00.000000'};
        return ok({'data': stored});
      }),
    );
  });

  tearDown(() async => fx.db.close());

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  void Function()? submit;
  bool? edited;

  /// Opens the document and taps Approve.
  Future<void> approve(
    WidgetTester tester, {
    OfflineRepository? repo,
    FormBuilderMode mode = FormBuilderMode.legacy,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: FormScreen(
            meta: _meta,
            document: Document(
              localId: _uuid,
              doctype: 'Visit',
              serverId: 'V-1',
              data: {...stored},
              modified: 0,
            ),
            repository: repo ?? fx.repo,
            api: client,
            mode: mode,
            registerSubmit: (t) => submit = t,
            onFormDirtyChanged: (dirty) => edited = dirty,
          ),
        ),
      ),
    );
    await settle(tester);
    await tester.tap(find.text('Actions'));
    await settle(tester);
    await tester.tap(find.text('Approve'));
    await settle(tester);
  }

  Future<Map<String, Object?>> local(WidgetTester tester) async =>
      (await tester.runAsync(() => fx.row('docs__visit', _uuid)))!;

  Future<List<String>> queue(WidgetTester tester) async => [
    for (final r in (await tester.runAsync(fx.outboxRows))!)
      '${r.operation.wireName}:${r.state.wireName}',
  ];

  Future<void> sync(WidgetTester tester) =>
      tester.runAsync(() => fx.engine.runOnce());

  for (final (shape, build)
      in <(String, Object? Function(Map<String, dynamic>))>[
        ('wrapped in "message"', (doc) => {'message': doc}),
        ('as it is', (doc) => doc),
      ]) {
    testWidgets('the returned document, $shape, is stored as synced and '
        'nothing is queued', (tester) async {
      reply = build;
      await approve(tester);

      expect(find.text('Workflow: Approve'), findsOneWidget);
      final row = await local(tester);
      expect(row['title'], 'first');
      expect(row['notes'], 'kept');
      expect(row['workflow_state'], 'Approved');
      expect(row['modified'], '2026-01-01 11:00:00.000000');
      expect(row['sync_status'], 'synced');
      expect(await queue(tester), isEmpty);

      await sync(tester);
      expect(fx.calls, isEmpty);
      expect(stored['title'], 'first');
      expect(stored['notes'], 'kept');
      expect(stored['workflow_state'], 'Approved');
    });
  }

  for (final (docstatus, what) in [(1, 'submits'), (2, 'cancels')]) {
    testWidgets('an action that $what the document is not sent a second '
        'time', (tester) async {
      docstatusAfter = docstatus;
      await approve(tester);

      expect((await local(tester))['docstatus'], docstatus);
      expect(await queue(tester), isEmpty);
    });
  }

  for (final (what, build)
      in <(String, Object? Function(Map<String, dynamic>))>[
        ('nothing', (_) => {'message': null}),
        ('no body', (_) => null),
        ('a text', (_) => {'message': 'Queued'}),
        ('a list', (_) => {'message': <Object>[]}),
        (
          'a document without its doctype',
          (doc) => {...doc}..remove('doctype'),
        ),
        (
          'another doctype',
          (doc) => {
            'message': {...doc, 'doctype': 'Task'},
          },
        ),
        (
          'another document',
          (doc) => {
            'message': {...doc, 'name': 'V-2'},
          },
        ),
      ]) {
    testWidgets('a reply with $what leaves the local document alone and '
        'shows an error', (tester) async {
      reply = build;
      final before = await local(tester);
      await approve(tester);

      expect(find.text('Workflow: Approve'), findsNothing);
      expect(
        find.textContaining('did not return the updated document'),
        findsOneWidget,
      );
      expect(await local(tester), before);
      expect(await queue(tester), isEmpty);
      expect(find.text('first'), findsOneWidget);
    });
  }

  for (final mode in FormBuilderMode.values) {
    testWidgets('${mode.name}: an edit saved after the action builds on the '
        'returned document', (tester) async {
      notesAfter = 'from the server';
      await approve(tester, mode: mode);
      expect(find.text('from the server'), findsOneWidget);
      await tester.enterText(find.byType(TextField).first, 'second');
      await settle(tester);
      submit!();
      await settle(tester);

      expect(await queue(tester), ['UPDATE:pending']);
      expect((await local(tester))['workflow_state'], 'Approved');
      await sync(tester);
      expect([for (final c in fx.calls) c.$1], ['PUT']);
      expect(stored['title'], 'second');
      expect(stored['workflow_state'], 'Approved');
      expect(stored['notes'], 'from the server');
      expect(stored['approver'], 'after');
      expect(await queue(tester), isEmpty);

      // The saved values are what later edits are compared with.
      await tester.enterText(find.byType(TextField).first, 'third');
      await settle(tester);
      expect(edited, isTrue);
      // The reactive form leaves out `approver`, which is not shown, so there it
      // goes on counting as edited.
      if (mode == FormBuilderMode.legacy) {
        await tester.enterText(find.byType(TextField).first, 'second');
        await settle(tester);
        expect(edited, isFalse);
      }
    });
  }

  // What should happen to an edit that was not sent yet is an open question.
  // This only says that it did not change by accident.
  testWidgets('a document with an unsent edit still takes the server copy and '
      'stays queued', (tester) async {
    reply = (doc) => doc;
    await tester.runAsync(
      () => fx.repo.saveDocument(
        doctype: 'Visit',
        data: {...stored, 'title': 'unsent'},
      ),
    );
    await approve(tester);

    final row = await local(tester);
    expect(row['title'], 'first');
    expect(row['workflow_state'], 'Approved');
    expect(row['sync_status'], 'dirty');
    expect(await queue(tester), ['UPDATE:pending']);
  });

  testWidgets('a copy that cannot be stored on the device does not make the '
      'action fail', (tester) async {
    await tester.runAsync(
      () => fx.db.rawDatabase.execute(
        'CREATE TRIGGER full BEFORE UPDATE ON docs__visit '
        "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
      ),
    );
    await approve(tester);
    expect(stored['workflow_state'], 'Approved');
    expect(find.text('Workflow: Approve'), findsOneWidget);
    expect(find.textContaining('disk full'), findsNothing);
  });

  group('online mode', () {
    late OfflineRepository online;

    setUp(() async {
      online = OfflineRepository(
        fx.db,
        localWriter: LocalWriter(fx.db.rawDatabase, (_) async => _meta),
        offlineMode: const OfflineMode(enabled: false, isPersisted: true),
        client: client,
        metaFetcher: (_) async => _meta,
      );
      await online.ensureSchemaForClosure(
        metas: {'Visit': _meta},
        childDoctypes: const {},
      );
    });

    for (final (shape, build)
        in <(String, Object? Function(Map<String, dynamic>))>[
          ('wrapped in "message"', (doc) => {'message': doc}),
          ('as it is', (doc) => doc),
        ]) {
      testWidgets('the document, returned $shape, is not written to the server '
          'again', (tester) async {
        reply = build;
        await approve(tester, repo: online);

        expect(find.text('Workflow: Approve'), findsOneWidget);
        expect(writes, isEmpty);
        expect((await local(tester))['workflow_state'], 'Approved');
        expect(await queue(tester), isEmpty);
      });
    }

    testWidgets('a document that has no copy on the device gets none', (
      tester,
    ) async {
      Future<List<Object?>> tables() async => [
        for (final r in await fx.db.rawDatabase.query(
          'sqlite_master',
          where: "type = 'table' AND name = 'docs__visit'",
        ))
          r['name'],
      ];
      await tester.runAsync(() async {
        await fx.db.rawDatabase.execute('DROP TABLE docs__visit');
        await fx.db.doctypeMetaDao.upsertMetaJson(
          'Visit',
          jsonEncode(_meta.toJson()),
        );
      });
      // As after a start of the app: it has made no table yet.
      online = OfflineRepository(
        fx.db,
        offlineMode: const OfflineMode(enabled: false, isPersisted: true),
        client: client,
        metaFetcher: (_) async => _meta,
      );
      await approve(tester, repo: online);

      expect(find.text('Workflow: Approve'), findsOneWidget);
      expect(await tester.runAsync(tables), isEmpty);
    });

    testWidgets('a reply without a document creates nothing on the server', (
      tester,
    ) async {
      reply = (_) => {'message': null};
      await approve(tester, repo: online);

      expect(writes, isEmpty);
      expect(
        find.textContaining('did not return the updated document'),
        findsOneWidget,
      );
    });

    for (final mode in FormBuilderMode.values) {
      testWidgets('${mode.name}: an edit saved after the action builds on the '
          'returned document', (tester) async {
        notesAfter = 'from the server';
        await approve(tester, repo: online, mode: mode);
        await tester.enterText(find.byType(TextField).first, 'second');
        await settle(tester);
        submit!();
        await settle(tester);

        final (method, body) = writes.single;
        expect(method, 'PUT');
        expect(body['title'], 'second');
        expect(body['workflow_state'], 'Approved');
        expect(body['notes'], 'from the server');
        expect(body['approver'], 'after');
        expect(body['modified'], '2026-01-01 11:00:00.000000');
      });
    }
  });
}
