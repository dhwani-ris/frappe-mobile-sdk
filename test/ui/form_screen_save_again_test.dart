// Saving more than once: on the same open screen, after a lost reply, and on a
// screen that is reused for another document.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/frappe_mobile_sdk.dart';
import 'package:frappe_mobile_sdk/src/services/local_writer.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../sync/offline_push_fixture.dart';

DocTypeMeta _visit({bool submittable = false}) => DocTypeMeta(
  name: 'Visit',
  fields: [
    DocField(fieldname: 'title', fieldtype: 'Data', label: 'Title'),
    DocField(fieldname: 'code', fieldtype: 'Data', label: 'Code'),
    DocField(fieldname: 'status', fieldtype: 'Data', hidden: true),
    DocField(fieldname: 'items', fieldtype: 'Table', options: 'Visit Item'),
  ],
  metaData: {'is_submittable': submittable ? 1 : 0},
);
final _item = DocTypeMeta(
  name: 'Visit Item',
  isTable: true,
  fields: [DocField(fieldname: 'label', fieldtype: 'Data', label: 'Label')],
);

const _uuid = '7b0a4c1e-6f0e-4f57-9a53-1c2d3e4f5a6b';

/// One document of a Frappe site, over HTTP.
class _Site {
  Map<String, dynamic>? doc;
  final log = <(String, Map<String, dynamic>)>[];

  /// Runs on every save, like a `validate` hook.
  void Function(Map<String, dynamic> doc)? hook;

  /// The next create is stored, but nobody hears of it.
  bool loseReply = false;
  bool _down = false;
  bool refuseSubmit = false;

  /// Replies to a write wait for this.
  Future<void>? hold;
  int _clock = 0;

  void restore() => _down = false;

  Map<String, dynamic> _save(Map<String, dynamic> body) {
    doc = {...?doc, ...body, 'doctype': 'Visit', 'name': 'V-1'};
    hook?.call(doc!);
    // Frappe names the rows it does not know.
    doc!['items'] = [
      for (final (i, r) in ((doc!['items'] as List?) ?? const []).indexed)
        {...r as Map<String, dynamic>, 'name': r['name'] ?? 'row-$_clock-$i'},
    ];
    doc!['modified'] = '2026-01-01 10:00:0${++_clock}.000000';
    return doc!;
  }

  late final client = FrappeClient(
    'http://localhost',
    httpClient: MockClient((req) async {
      if (_down) throw http.ClientException('connection lost');
      http.Response answer(Object? body, [int status = 200]) => http.Response(
        jsonEncode(body),
        status,
        headers: const {'content-type': 'application/json'},
      );
      if (req.url.path.endsWith('get_list')) {
        return answer({
          'message': [
            if (doc != null) {'name': 'V-1'},
          ],
        });
      }
      if (req.method == 'GET') return answer({'data': doc ?? {}});
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      log.add((req.method, body));
      if (req.method == 'POST') {
        if (doc != null) {
          return answer({
            'exc_type': 'UniqueValidationError',
            'exception':
                'frappe.exceptions.UniqueValidationError: mobile_uuid '
                'must be unique',
          }, 417);
        }
        _save(body);
        if (loseReply) {
          loseReply = false;
          _down = true;
          throw http.ClientException('connection lost');
        }
        return answer({'data': doc});
      }
      if (refuseSubmit && body['docstatus'] == 1) {
        return answer({
          'exc_type': 'ValidationError',
          'exception': 'frappe.exceptions.ValidationError: not yet',
        }, 417);
      }
      if (body.containsKey('modified') &&
          body['modified'] != doc!['modified']) {
        return answer({
          'exc_type': 'TimestampMismatchError',
          'exception': 'frappe.exceptions.TimestampMismatchError: modified',
        }, 417);
      }
      final saved = {..._save(body)};
      await hold;
      return answer({'data': saved});
    }),
  );

  List<String> get methods => [for (final (m, _) in log) m];
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late OfflinePushFixture fx;
  late OfflineRepository online;
  late _Site site;
  void Function()? submit;

  setUp(() => site = _Site());
  tearDown(() async => fx.db.close());

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> prepare(WidgetTester tester, {DocTypeMeta? meta}) async {
    final m = meta ?? _visit();
    final metas = {'Visit': m, 'Visit Item': _item};
    await tester.runAsync(() async {
      fx = await OfflinePushFixture.create([m, _item]);
      online = OfflineRepository(
        fx.db,
        localWriter: LocalWriter(fx.db.rawDatabase, (d) async => metas[d]!),
        offlineMode: const OfflineMode(enabled: false, isPersisted: true),
        client: site.client,
        metaFetcher: (d) async => metas[d]!,
      );
      await online.ensureSchemaForClosure(
        metas: metas,
        childDoctypes: const {'Visit Item'},
      );
    });
  }

  Future<void> open(
    WidgetTester tester,
    FormBuilderMode mode, {
    required Document document,
    DocTypeMeta? meta,
    OfflineRepository? repository,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: FormScreen(
            meta: meta ?? _visit(),
            showWorkflowActions: false,
            document: document,
            repository: repository ?? online,
            api: site.client,
            mode: mode,
            registerSubmit: (t) => submit = t,
          ),
        ),
      ),
    );
    await settle(tester);
  }

  Document onServer() => Document(
    localId: _uuid,
    doctype: 'Visit',
    serverId: 'V-1',
    data: {...site.doc!},
    modified: 0,
  );
  Document onDevice(Map<String, dynamic> data) =>
      Document(localId: _uuid, doctype: 'Visit', data: data, modified: 0);

  Future<void> type(WidgetTester tester, int field, String text) async {
    await tester.enterText(find.byType(TextField).at(field), text);
    await settle(tester);
  }

  Future<void> save(WidgetTester tester) async {
    submit!();
    await settle(tester);
  }

  for (final mode in FormBuilderMode.values) {
    group(mode.name, () {
      testWidgets('a value that is typed, saved, cleared and saved is cleared '
          'on the server', (tester) async {
        await prepare(tester);
        site.doc = {'name': 'V-1', 'title': 'A', 'modified': 'm0'};
        await open(tester, mode, document: onServer());
        await type(tester, 1, 'X');
        await save(tester);
        expect(site.doc!['code'], 'X');
        await type(tester, 1, '');
        await save(tester);

        expect(site.methods, ['PUT', 'PUT']);
        expect(site.doc!['code'], '');
        expect(find.text('Saved successfully'), findsOneWidget);
      });

      testWidgets('a second Save while the first one runs is not sent: the '
          'fields are locked, so it has nothing new', (tester) async {
        await prepare(tester);
        site.doc = {'name': 'V-1', 'title': 'A', 'modified': 'm0'};
        await open(tester, mode, document: onServer());
        await type(tester, 1, 'X');
        final reply = Completer<void>();
        site.hold = reply.future;
        await save(tester);
        await save(tester);
        reply.complete();
        await settle(tester);

        expect(site.methods, ['PUT']);
        expect(find.text('Saved successfully'), findsOneWidget);
        expect(find.textContaining('TimestampMismatchError'), findsNothing);
      });

      testWidgets('the reply to a save does not end up in the document that '
          'the host shows by then', (tester) async {
        await prepare(tester);
        site.doc = {'name': 'V-1', 'title': 'A', 'modified': 'm0'};
        await open(tester, mode, document: onServer());
        await type(tester, 1, 'X');
        final reply = Completer<void>();
        site.hold = reply.future;
        await save(tester);
        await open(
          tester,
          mode,
          document: Document(
            localId: '2c8f1a5e-0b7d-4c3a-8e66-9d0c1b2a3f44',
            doctype: 'Visit',
            serverId: 'V-2',
            data: const {'title': 'B'},
            modified: 0,
          ),
        );
        site.hold = null;
        reply.complete();
        await settle(tester);
        final stored = await tester.runAsync(
          () => fx.db.rawDatabase.query('docs__visit'),
        );
        expect(
          [for (final r in stored!) (r['server_name'], r['title'], r['code'])],
          [('V-1', 'A', 'X')],
        );
        await type(tester, 0, 'B2');
        await save(tester);

        expect(site.log.last.$2, {'title': 'B2'});
      });

      testWidgets('the second save keeps what the server set in the first', (
        tester,
      ) async {
        await prepare(tester);
        site
          ..doc = {
            'name': 'V-1',
            'title': 'a',
            'status': 'New',
            'modified': 'm0',
            'items': [
              {'label': 'one'},
            ],
          }
          ..hook = (d) => d
            ..['status'] = 'Checked'
            ..['title'] = '${d['title']}'.toUpperCase();
        await open(tester, mode, document: onServer());
        await type(tester, 1, 'X');
        await save(tester);
        final row = (site.doc!['items'] as List).single as Map;
        await type(tester, 1, 'Y');
        await save(tester);

        final (_, second) = site.log.last;
        expect(second['code'], 'Y');
        expect(second['status'], 'Checked');
        expect(second['title'], 'A');
        expect((second['items'] as List).single['name'], row['name']);
      });

      testWidgets('a record that was never sent is created once, then '
          'updated', (tester) async {
        await prepare(tester);
        await open(tester, mode, document: onDevice(const {'title': 'A'}));
        await save(tester);
        await type(tester, 0, 'second');
        await save(tester);

        expect(site.methods, ['POST', 'PUT']);
        expect(site.doc!['title'], 'second');
      });

      testWidgets('a create whose reply was lost: an edit made after a restart '
          'reaches the server', (tester) async {
        await prepare(tester);
        site.doc = {
          'name': 'V-1',
          'title': 'A',
          'status': 'Open',
          'modified': 'm0',
        };
        await open(
          tester,
          mode,
          document: onDevice(const {'title': 'A', 'status': null}),
        );
        await type(tester, 0, 'second');
        await save(tester);

        expect(site.doc!['title'], 'second');
        expect(site.doc!['status'], 'Open', reason: 'set by the server');
        final row = await tester.runAsync(() => fx.row('docs__visit', _uuid));
        expect((row!['title'], row['status']), ('second', 'Open'));
      });

      testWidgets('without an edit it is not sent again: a user may be allowed '
          'to create but not to change', (tester) async {
        await prepare(tester);
        site.doc = {
          'name': 'V-1',
          'title': 'A',
          'modified': 'm0',
          'items': [
            {'name': 'r1', 'label': 'one', 'parent': 'V-1', 'idx': 1},
          ],
        };
        await open(
          tester,
          mode,
          document: onDevice(const {
            'title': 'A',
            'items': [
              {'label': 'one'},
            ],
          }),
        );
        await save(tester);

        expect(site.methods, ['POST']);
        expect(find.text('Saved successfully'), findsOneWidget);
      });

      testWidgets('a create whose reply was lost, corrected on the same '
          'screen, also when a value is cleared', (tester) async {
        await prepare(tester);
        site.loseReply = true;
        await open(tester, mode, document: onDevice(const {'title': 'A'}));
        await type(tester, 1, 'typo');
        await save(tester);
        expect(find.text('Saved successfully'), findsNothing);
        site.restore();
        await type(tester, 1, '');
        await save(tester);

        expect(site.doc!['code'], anyOf('', isNull));
        expect(find.text('Saved successfully'), findsOneWidget);
      });

      testWidgets('a submitted record is read-only after the save', (
        tester,
      ) async {
        final meta = _visit(submittable: true);
        await prepare(tester, meta: meta);
        site.doc = {
          'name': 'V-1',
          'title': 'A',
          'docstatus': 0,
          'modified': 'm0',
        };
        await open(tester, mode, meta: meta, document: onServer());
        await type(tester, 0, 'B');
        await save(tester);

        expect(site.doc!['docstatus'], 1);
        expect(
          tester.widget<TextField>(find.byType(TextField).first).enabled,
          isFalse,
        );
      });

      testWidgets('a refused submit can be corrected: the save before it '
          'counts', (tester) async {
        final meta = _visit(submittable: true);
        await prepare(tester, meta: meta);
        site
          ..doc = {
            'name': 'V-1',
            'title': 'A',
            'docstatus': 0,
            'modified': 'm0',
          }
          ..refuseSubmit = true;
        await open(tester, mode, meta: meta, document: onServer());
        await type(tester, 0, 'B');
        await save(tester);
        expect(find.textContaining('not yet'), findsOneWidget);
        site.refuseSubmit = false;
        await type(tester, 0, 'C');
        await save(tester);

        expect((site.doc!['title'], site.doc!['docstatus']), ('C', 1));
      });

      testWidgets('new data for the same document is shown while nothing is '
          'typed', (tester) async {
        await prepare(tester);
        site.doc = {'name': 'V-1', 'title': 'A', 'modified': 'm0'};
        await open(tester, mode, document: onServer());
        site.doc!['title'] = 'from a sync';
        await open(tester, mode, document: onServer());
        expect(find.text('from a sync'), findsOneWidget);

        // The host rebuilds with an equal copy, as after any setState.
        await type(tester, 1, 'typed');
        await open(tester, mode, document: onServer());
        expect(find.text('typed'), findsOneWidget);
      });

      testWidgets('a screen reused for another document shows and saves that '
          'one', (tester) async {
        await prepare(tester);
        Document doc(String id, String title) => Document(
          localId: id,
          doctype: 'Visit',
          serverId: 'S-$id',
          data: {'title': title, 'name': 'S-$id'},
          modified: 0,
        );
        await tester.runAsync(() async {
          for (final (id, title) in [('a', 'Alpha'), ('b', 'Beta')]) {
            await fx.repo.applyServerDocument(
              doctype: 'Visit',
              serverName: 'S-$id',
              data: {'name': 'S-$id', 'mobile_uuid': id, 'title': title},
            );
          }
        });
        final rows = await tester.runAsync(
          () => fx.db.rawDatabase.query('docs__visit', orderBy: 'title'),
        );
        final [alpha, beta] = [
          for (final r in rows!) r['mobile_uuid']! as String,
        ];
        await open(
          tester,
          mode,
          repository: fx.repo,
          document: doc(alpha, 'Alpha'),
        );
        await open(
          tester,
          mode,
          repository: fx.repo,
          document: doc(beta, 'Beta'),
        );
        await type(tester, 1, 'only the code');
        await save(tester);

        final row = await tester.runAsync(() => fx.row('docs__visit', beta));
        expect((row!['title'], row['code']), ('Beta', 'only the code'));
      });
    });
  }
}
