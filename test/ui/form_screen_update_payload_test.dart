import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/frappe_mobile_sdk.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// What FormScreen sends when it updates a document online.
void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  final meta = DocTypeMeta(
    name: 'Region',
    fields: [
      DocField(fieldname: 'title', fieldtype: 'Data', label: 'Title'),
      DocField(fieldname: 'note', fieldtype: 'Data', label: 'Note'),
      DocField(fieldname: 'code', fieldtype: 'Data', label: 'Code'),
      DocField(fieldname: 'rows', fieldtype: 'Table', options: 'Region Row'),
      DocField(fieldname: 'lft', fieldtype: 'Int', hidden: true),
      DocField(fieldname: 'rgt', fieldtype: 'Int', hidden: true),
    ],
    metaData: {'is_tree': 1},
  );

  for (final mode in FormBuilderMode.values) {
    testWidgets('${mode.name}: only what was loaded or typed is sent', (
      tester,
    ) async {
      final db = (await tester.runAsync(AppDatabase.inMemoryDatabase))!;
      final puts = <Map<String, dynamic>>[];
      final client = FrappeClient(
        'https://example.test',
        httpClient: MockClient((req) async {
          if (req.method == 'PUT') {
            puts.add(jsonDecode(req.body) as Map<String, dynamic>);
          }
          return http.Response('{"data":{"name":"R-1"}}', 200);
        }),
      );
      void Function()? submit;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FormScreen(
              meta: meta,
              // `code` and `rows` are fields the loaded copy knows nothing of.
              document: Document(
                localId: 'u1',
                doctype: 'Region',
                serverId: 'R-1',
                data: {'title': 'A', 'note': 'old', 'lft': 4, 'rgt': 5},
                modified: 0,
              ),
              repository: OfflineRepository(
                db,
                offlineMode: const OfflineMode(
                  enabled: false,
                  isPersisted: true,
                ),
                client: client,
                metaFetcher: (_) async => meta,
              ),
              api: client,
              mode: mode,
              registerSubmit: (trigger) => submit = trigger,
            ),
          ),
        ),
      );
      Future<void> settle() async {
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      await settle();
      await tester.enterText(find.byType(TextField).at(0), 'B');
      await tester.enterText(find.byType(TextField).at(1), '');
      await tester.runAsync(() async {
        submit!();
        await tester.pump();
        await Future<void>.delayed(const Duration(seconds: 1));
      });
      await settle();

      expect(puts, hasLength(1));
      expect(puts.single['title'], 'B');
      expect(puts.single, containsPair('note', ''));
      for (final key in ['code', 'rows', 'lft', 'rgt']) {
        expect(puts.single.keys, isNot(contains(key)));
      }
    });
  }
}
