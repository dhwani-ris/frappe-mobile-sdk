import 'package:frappe_mobile_sdk/src/concurrency/concurrency_pool.dart';
import 'package:frappe_mobile_sdk/src/database/app_database.dart';
import 'package:frappe_mobile_sdk/src/database/daos/outbox_dao.dart';
import 'package:frappe_mobile_sdk/src/database/daos/pending_attachment_dao.dart';
import 'package:frappe_mobile_sdk/src/models/doc_type_meta.dart';
import 'package:frappe_mobile_sdk/src/models/offline_mode.dart';
import 'package:frappe_mobile_sdk/src/models/outbox_row.dart';
import 'package:frappe_mobile_sdk/src/services/local_writer.dart';
import 'package:frappe_mobile_sdk/src/services/offline_repository.dart';
import 'package:frappe_mobile_sdk/src/sync/idempotency_strategy.dart';
import 'package:frappe_mobile_sdk/src/sync/push_engine.dart';
import 'package:frappe_mobile_sdk/src/sync/sync_state_notifier.dart';

/// The real repository and push engine over an in-memory database, for tests
/// that save documents and look at what reaches the server.
///
/// [metas] holds the parent doctype(s) and their child doctypes.
class OfflinePushFixture {
  OfflinePushFixture._(this.db, this.metas, this.repo);

  final AppDatabase db;
  final Map<String, DocTypeMeta> metas;
  final OfflineRepository repo;

  /// Every call made to the server: method, payload, server name.
  final calls = <(String, Map<String, Object?>, String?)>[];

  /// What the server answers. Set by the test.
  late PushHttpSendFn onSend;
  PushServerLookupByUuidFn? lookupByUuid;
  PushServerFetchFn? fetch;

  static Future<OfflinePushFixture> create(List<DocTypeMeta> metas) async {
    final byName = {for (final m in metas) m.name: m};
    final db = await AppDatabase.inMemoryDatabase();
    Future<DocTypeMeta> metaOf(String doctype) async => byName[doctype]!;
    final repo = OfflineRepository(
      db,
      localWriter: LocalWriter(db.rawDatabase, metaOf),
      offlineMode: const OfflineMode(enabled: true, isPersisted: true),
      metaFetcher: metaOf,
    );
    await repo.ensureSchemaForClosure(
      metas: byName,
      childDoctypes: {
        for (final m in metas)
          if (m.isTable) m.name,
      },
    );
    return OfflinePushFixture._(db, byName, repo);
  }

  /// Whether the server refuses a second create with the same `mobile_uuid`.
  /// Set it before the first use of [engine].
  bool serverHasDedupHook = true;

  late final OutboxDao outbox = OutboxDao(db.rawDatabase);

  late final PushEngine engine = newEngine();

  /// Another engine over the same database, as after an app restart.
  PushEngine newEngine() => PushEngine(
    db: db.rawDatabase,
    outboxDao: outbox,
    attachmentDao: PendingAttachmentDao(db.rawDatabase),
    metaDao: db.doctypeMetaDao,
    pool: ConcurrencyPool(maxConcurrent: 2),
    notifier: SyncStateNotifier(),
    idempotencyStrategy: IdempotencyStrategy(
      serverHasDedupHook: serverHasDedupHook,
    ),
    metaResolver: (d) async => metas[d]!,
    childMetaResolver: (d) async => metas[d]!,
    resolveServerName: (_, _) async => null,
    attachmentUploader:
        (file, {doctype, docname, fileName, isPrivate = true}) =>
            throw UnimplementedError('no attachments in this test'),
    serverFetcher: (doctype, name) => fetch!(doctype, name),
    serverLookupByUuid: (doctype, uuid) async =>
        await lookupByUuid?.call(doctype, uuid),
    send: (method, payload, serverName) {
      calls.add((method, payload, serverName));
      return onSend(method, payload, serverName);
    },
    networkBackoff: const [Duration.zero],
    attachmentBackoff: const [Duration.zero],
  );

  Future<Map<String, Object?>> row(String table, String mobileUuid) async =>
      (await db.rawDatabase.query(
        table,
        where: 'mobile_uuid = ?',
        whereArgs: [mobileUuid],
      )).single;

  Future<List<OutboxRow>> outboxRows() async => [
    for (final r in await db.rawDatabase.query('outbox', orderBy: 'id'))
      OutboxRow.fromMap(r),
  ];
}
