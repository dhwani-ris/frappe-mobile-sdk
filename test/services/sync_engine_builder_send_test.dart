import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/api/client.dart';
import 'package:frappe_mobile_sdk/src/api/exceptions.dart';
import 'package:frappe_mobile_sdk/src/database/app_database.dart';
import 'package:frappe_mobile_sdk/src/models/doc_field.dart';
import 'package:frappe_mobile_sdk/src/models/doc_type_meta.dart';
import 'package:frappe_mobile_sdk/src/models/offline_mode.dart';
import 'package:frappe_mobile_sdk/src/models/outbox_row.dart';
import 'package:frappe_mobile_sdk/src/services/local_writer.dart';
import 'package:frappe_mobile_sdk/src/services/offline_repository.dart';
import 'package:frappe_mobile_sdk/src/services/sync_engine_builder.dart';
import 'package:frappe_mobile_sdk/src/sync/push_error.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _RecordingClient extends http.BaseClient {
  final List<({String method, String url, String body})> calls = [];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = request is http.Request ? request.body : '';
    calls.add((
      method: request.method,
      url: request.url.toString(),
      body: body,
    ));
    final responseBody =
        '{"data": {"name": "CUST-001", "modified": "2026-05-07 10:00:00"}}';
    return http.StreamedResponse(
      Stream.fromIterable([responseBody.codeUnits]),
      200,
      headers: const {'content-type': 'application/json'},
    );
  }
}

DocTypeMeta _customerMeta() => DocTypeMeta(
  name: 'Customer',
  isTable: false,
  fields: [DocField(fieldname: 'customer_name', fieldtype: 'Data')],
);

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase appDb;

  setUp(() async {
    appDb = await AppDatabase.inMemoryDatabase();
  });

  tearDown(() async => appDb.close());

  group('isDeadlockApiException', () {
    test('true for exc_type == QueryDeadlockError', () {
      final e = ApiException('Internal Server Error', 500, {
        'exc_type': 'QueryDeadlockError',
        'exception':
            "frappe.exceptions.QueryDeadlockError: (1213, 'Deadlock "
            "found when trying to get lock; try restarting transaction')",
      });
      expect(isDeadlockApiException(e), isTrue);
    });

    test('true when only the message text carries the signature', () {
      final e = ApiException(
        "QueryDeadlockError: (1213, 'Deadlock found when trying to get lock')",
        500,
      );
      expect(isDeadlockApiException(e), isTrue);
    });

    test('false for an unrelated 500 (no false positives)', () {
      final e = ApiException('Something else broke', 500, {
        'exc_type': 'ValidationError',
      });
      expect(isDeadlockApiException(e), isFalse);
    });

    test('false for a permission error', () {
      final e = ApiException('Not permitted', 403, {
        'exc_type': 'PermissionError',
      });
      expect(isDeadlockApiException(e), isFalse);
    });
  });

  group('looking a record up by its mobile_uuid', () {
    Future<Map<String, dynamic>?> lookUp(MockClientHandler answer) =>
        lookupByMobileUuid(
          FrappeClient('http://localhost', httpClient: MockClient(answer)),
          'Customer',
          'u1',
        );
    http.Response json(int status, String body) => http.Response(
      body,
      status,
      headers: const {'content-type': 'application/json'},
    );

    test('an expired login is not "none"', () async {
      await expectLater(
        lookUp((_) async => json(401, '{"exc_type":"AuthenticationError"}')),
        throwsA(isA<NetworkError>()),
      );
    });

    test('found', () async {
      final found = await lookUp(
        (_) async => json(200, '{"message":[{"name":"C-1"}]}'),
      );
      expect(found?['name'], 'C-1');
    });

    test('not there', () async {
      expect(await lookUp((_) async => json(200, '{"message":[]}')), isNull);
    });

    for (final status in [403, 417, 500]) {
      test('a question refused with $status is not "none"', () async {
        await expectLater(
          lookUp((_) async => json(status, '{"exc_type":"SomeError"}')),
          throwsA(isA<ServerRejection>().having((e) => e.status, '', status)),
        );
      });
    }

    test('an unreachable or restarting server is not an answer', () async {
      await expectLater(
        lookUp((_) async => throw http.ClientException('refused')),
        throwsA(isA<NetworkError>()),
      );
      await expectLater(
        lookUp((_) async => http.Response('<html>', 503)),
        throwsA(isA<NetworkError>()),
      );
    });
  });

  test('PushEngine drives the send callback to POST /api/resource/{doctype} '
      'on INSERT', () async {
    final recorder = _RecordingClient();
    final client = FrappeClient('http://localhost', httpClient: recorder);
    final pack = await SyncEngineBuilder.build(
      database: appDb,
      client: client,
      metaResolver: (_) async => _customerMeta(),
      runPullFn: () async => const <String>{},
      applyServerDoc: (_, _) async {},
      runPullForDoctypes: (_) async {},
      concurrencyOverride: 2,
    );

    final raw = appDb.rawDatabase;
    await raw.execute('''
        CREATE TABLE docs__customer (
          mobile_uuid TEXT PRIMARY KEY,
          server_name TEXT,
          sync_status TEXT NOT NULL DEFAULT 'dirty',
          sync_error TEXT,
          error_code TEXT,
          sync_attempts INTEGER NOT NULL DEFAULT 0,
          last_attempt_at INTEGER,
          sync_op TEXT,
          push_base_payload TEXT,
          docstatus INTEGER NOT NULL DEFAULT 0,
          modified TEXT,
          local_modified INTEGER NOT NULL,
          pulled_at INTEGER,
          customer_name TEXT
        )
      ''');
    await raw.insert('docs__customer', {
      'mobile_uuid': 'u1',
      'sync_status': 'dirty',
      'sync_op': 'INSERT',
      'local_modified': 1,
      'customer_name': 'Acme',
    });
    await raw.insert('outbox', {
      'doctype': 'Customer',
      'mobile_uuid': 'u1',
      'operation': OutboxOperation.insert.wireName,
      'state': OutboxState.pending.wireName,
      'created_at': 100,
    });

    await pack.pushEngine.runOnce();

    // Assert that an HTTP POST landed on /api/resource/Customer with the
    // user field in the body.
    final post = recorder.calls.firstWhere(
      (c) => c.method == 'POST' && c.url.contains('/api/resource/Customer'),
      orElse: () => (method: '', url: '', body: ''),
    );
    expect(post.method, 'POST', reason: 'recorded calls: ${recorder.calls}');
    expect(post.url, contains('/api/resource/Customer'));
    expect(post.body, contains('"customer_name":"Acme"'));
  });

  test('a create that was tried before is looked up on the server, not sent '
      'again', () async {
    final posts = <String>[];
    final client = FrappeClient(
      'http://localhost',
      httpClient: MockClient((req) async {
        if (req.url.path.endsWith('get_list')) {
          return http.Response('{"message":[{"name":"C-1"}]}', 200);
        }
        if (req.method == 'POST') posts.add(req.url.path);
        return http.Response(
          '{"data":{"name":"C-1","customer_name":"Acme",'
          '"modified":"2026-01-01 00:00:00"}}',
          200,
        );
      }),
    );
    final repo = OfflineRepository(
      appDb,
      localWriter: LocalWriter(appDb.rawDatabase, (_) async => _customerMeta()),
      offlineMode: const OfflineMode(enabled: true, isPersisted: true),
      metaFetcher: (_) async => _customerMeta(),
    );
    await repo.ensureSchemaForClosure(
      metas: {'Customer': _customerMeta()},
      childDoctypes: const {},
    );
    await repo.saveDocument(
      doctype: 'Customer',
      data: {'mobile_uuid': 'u1', 'customer_name': 'Acme'},
    );
    // As the app left it when it was closed before the reply came.
    await appDb.rawDatabase.update('docs__customer', {'sync_attempts': 1});
    final pack = await SyncEngineBuilder.build(
      database: appDb,
      client: client,
      metaResolver: (_) async => _customerMeta(),
      runPullFn: () async => const <String>{},
      applyServerDoc: (_, _) async {},
      runPullForDoctypes: (_) async {},
    );

    await pack.pushEngine.runOnce();

    expect(posts, isEmpty);
    final row = (await appDb.rawDatabase.query('docs__customer')).single;
    expect(row['server_name'], 'C-1');
    expect(row['sync_status'], 'synced');
  });
}
