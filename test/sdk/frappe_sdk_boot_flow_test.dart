// FrappeSDK.initialize() — the real boot path a host app runs before its first
// frame (not FrappeSDK.forTesting). A file database under sqflite_ffi, mocked
// secure storage, and a loopback server for the mobile_auth endpoints.
//
// Contracts (frappe_sdk.dart):
//   * initialize() is idempotent and concurrent calls share ONE init
//     (_initInFlight, :384-409);
//   * after init every service getter is wired and the client carries the
//     `*` expander (:531-538);
//   * login through `sdk.auth` makes `sdk.isAuthenticated` true, and the token
//     survives into a second SDK instance's restoreSession (an app restart);
//   * logout(clearDatabase: false) ends the session but keeps local data.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/frappe_mobile_sdk.dart';
import 'package:frappe_mobile_sdk/src/utils/media_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// The widget-test binding answers every HttpClient request with 400; this
/// restores real sockets (to the loopback server only) for the test body.
class _RealHttp extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late HttpServer server;
  final hits = <String>[];

  /// Link fields per doctype, for the `getdoctype` answers.
  const links = {
    'Visit': ['User', 'Village'],
    'User': ['Role Profile'],
  };
  final described = <String?>[];

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    FlutterSecureStorage.setMockInitialValues({});
    // connectivity_plus: report wifi so boot probes see "online".
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('dev.fluttercommunity.plus/connectivity'),
          (call) async => ['wifi'],
        );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
          const EventChannel('dev.fluttercommunity.plus/connectivity_status'),
          MockStreamHandler.inline(onListen: (_, _) {}),
        );
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      hits.add(req.uri.path);
      final sent = await req.fold(<int>[], (all, part) => all..addAll(part));
      final path = req.uri.path;
      Object body = {'message': null};
      if (path.endsWith('mobile_auth.login')) {
        body = {
          'access_token': 'access-1',
          'refresh_token': 'refresh-1',
          'user': 'tester@test.invalid',
          'full_name': 'Test User',
          'roles': ['Tester'],
        };
      } else if (path.endsWith('getdoctype')) {
        final doctype = req.uri.queryParameters['doctype'];
        described.add(doctype);
        body = {
          'docs': [
            {
              'name': doctype,
              'fields': [
                {'fieldname': 'title', 'fieldtype': 'Data'},
                for (final target in links[doctype] ?? const <String>[])
                  {
                    'fieldname': target.toLowerCase().replaceAll(' ', '_'),
                    'fieldtype': 'Link',
                    'options': target,
                  },
              ],
            },
          ],
        };
      } else if (path.endsWith('get_list')) {
        body = {'message': <Object>[]};
      } else if (path.endsWith('upload_file')) {
        body = {
          'message': {'name': 'F-1', 'file_url': '/files/photo.jpg'},
        };
      } else if (path.startsWith('/api/resource/')) {
        body = {
          'data': {
            ...jsonDecode(utf8.decode(sent)) as Map<String, dynamic>,
            'name': 'V-1',
            'modified': '2026-01-01 00:00:00',
          },
        };
      }
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        // An open connection leaves a timer behind, which testWidgets refuses.
        ..persistentConnection = false
        ..write(jsonEncode(body));
      await req.response.close();
    });
  });

  tearDownAll(() => server.close(force: true));

  // The database is one instance per process: closed, the next test gets the
  // one it names.
  tearDown(() async => (await AppDatabase.getInstance()).close());

  final appName = 'boot_flow_${DateTime.now().microsecondsSinceEpoch}';
  String base() => 'http://127.0.0.1:${server.port}';

  /// The Visit form, with its table on the device.
  Future<void> provisionVisit(FrappeSDK sdk) async {
    final meta = DocTypeMeta(
      name: 'Visit',
      fields: [
        DocField(fieldname: 'title', fieldtype: 'Data'),
        DocField(fieldname: 'photo', fieldtype: 'Attach Image'),
      ],
    );
    await sdk.database.doctypeMetaDao.upsertMetaJson(
      'Visit',
      jsonEncode(meta.toJson()),
    );
    await sdk.repository.ensureSchemaForClosure(
      metas: {'Visit': meta},
      childDoctypes: const {},
    );
  }

  test('boot, login, "restart", restore, logout', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final sdk = FrappeSDK(baseUrl: base(), databaseAppName: appName);

      // Concurrent callers share one initialisation.
      await Future.wait([sdk.initialize(), sdk.initialize()]);
      await sdk.initialize(); // idempotent

      expect(sdk.isAuthenticated, isFalse);
      expect(sdk.auth, isNotNull);
      expect(sdk.meta, isNotNull);
      expect(sdk.repository, isNotNull);
      expect(sdk.sync, isNotNull);
      expect(sdk.linkOptions, isNotNull);
      expect(sdk.permissions, isNotNull);
      expect(sdk.security, isNotNull);
      expect(sdk.auth.client!.doctype.starFieldsResolver, isNotNull);

      await sdk.auth.login('tester@test.invalid', 'pw');
      expect(sdk.isAuthenticated, isTrue);
      expect(sdk.roles, ['Tester']);
      expect(sdk.currentUser?.email, 'tester@test.invalid');

      // A second SDK over the same database = the next cold start.
      final restarted = FrappeSDK(baseUrl: base(), databaseAppName: appName);
      await restarted.initialize();
      expect(await restarted.auth.restoreSession(), isTrue);
      expect(restarted.isAuthenticated, isTrue);
      expect(
        restarted.auth.client!.requestHeaders['Authorization'],
        'Bearer access-1',
      );

      await restarted.logout(clearDatabase: false);
      expect(restarted.isAuthenticated, isFalse);
      expect(await restarted.auth.restoreSession(), isFalse);

      await restarted.dispose();
      await sdk.dispose();
    }, _RealHttp());
  });

  test('skipLinkedDoctypes keeps a linked doctype, and what it links to, out '
      'of the download', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final sdk = FrappeSDK(
        baseUrl: base(),
        databaseAppName: '${appName}_skip',
        skipLinkedDoctypes: const {'User'},
      );
      await sdk.initialize(false);
      addTearDown(sdk.dispose);
      sdk.flipOfflineModeForTesting(
        const OfflineMode(enabled: true, isPersisted: true),
      );
      await sdk.meta.updateMobileFormDoctypesForTest([
        const MobileFormName(mobileDoctype: 'Visit'),
      ]);
      described.clear();

      await sdk.syncController!.syncNow(mode: SyncMode.pullOnly);

      expect(described.toSet(), {'Visit', 'Village'});
    }, _RealHttp());
  });

  for (final documentsFirst in [false, true]) {
    test(
      'sendDocumentsBeforeAttachments ${documentsFirst ? 'on' : 'left out'}'
      ': the ${documentsFirst ? 'document' : 'file'} is sent first',
      () async {
        final files = await Directory.systemTemp.createTemp('boot_flow');
        MediaStore.overrideRootForTest(files.path);
        addTearDown(() async {
          MediaStore.overrideRootForTest(null);
          await files.delete(recursive: true);
        });
        await HttpOverrides.runWithHttpOverrides(() async {
          final name = '${appName}_first_$documentsFirst';
          final sdk = documentsFirst
              ? FrappeSDK(
                  baseUrl: base(),
                  databaseAppName: name,
                  sendDocumentsBeforeAttachments: true,
                )
              : FrappeSDK(baseUrl: base(), databaseAppName: name);
          await sdk.initialize(false);
          addTearDown(sdk.dispose);
          sdk.flipOfflineModeForTesting(
            const OfflineMode(enabled: true, isPersisted: true),
          );
          await provisionVisit(sdk);
          final photo = File('${files.path}/photo.jpg')..writeAsStringSync('x');
          await sdk.repository.saveDocument(
            doctype: 'Visit',
            data: {'title': 'A', 'photo': photo.path},
          );
          hits.clear();

          await sdk.syncController!.syncNow(mode: SyncMode.pushOnly);

          const upload = '/api/method/upload_file';
          expect(
            hits.where((h) => h == upload || h.startsWith('/api/resource/')),
            documentsFirst
                ? ['/api/resource/Visit', upload, '/api/resource/Visit/V-1']
                : [upload, '/api/resource/Visit'],
          );
        }, _RealHttp());
      },
    );
  }

  testWidgets('confirmLogout without syncNow: "Sync now" sends the queue and '
      'downloads nothing', (tester) async {
    // All of it outside the test clock: the taps start real database and
    // network work.
    await tester.runAsync(
      () => HttpOverrides.runWithHttpOverrides(() async {
        final sdk = FrappeSDK(
          baseUrl: base(),
          databaseAppName: '${appName}_logout',
        );
        await sdk.initialize(false);
        sdk.flipOfflineModeForTesting(
          const OfflineMode(enabled: true, isPersisted: true),
        );
        await provisionVisit(sdk);
        // A full sync would now ask for the records of this form.
        await sdk.meta.updateMobileFormDoctypesForTest([
          const MobileFormName(mobileDoctype: 'Visit'),
        ]);
        await sdk.repository.saveDocument(
          doctype: 'Visit',
          data: {'title': 'A'},
        );
        hits.clear();
        bool? mayLogOut;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () async =>
                    mayLogOut = await confirmLogout(context, sdk),
                child: const Text('Leave'),
              ),
            ),
          ),
        );
        Future<void> tapWhenShown(String text) async {
          final button = find.text(text);
          for (var i = 0; i < 500 && button.evaluate().isEmpty; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            await tester.pump(const Duration(milliseconds: 100));
          }
          await tester.pump(const Duration(milliseconds: 500));
          await tester.tap(button.last); // the title may say the same
        }

        await tapWhenShown('Leave');
        await tapWhenShown('Sync now');
        // Nothing is left on the device, so the plain question follows.
        await tapWhenShown('Logout');
        await tester.pumpAndSettle();
        expect(hits, ['/api/resource/Visit']);
        expect(mayLogOut, isTrue);
        await sdk.dispose();
      }, _RealHttp()),
    );
  });
}
