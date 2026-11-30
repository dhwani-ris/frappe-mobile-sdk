import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import '../api/client.dart';
import '../api/exceptions.dart';
import '../concurrency/concurrency_pool.dart';
import '../concurrency/device_tier.dart';
import '../concurrency/write_queue.dart';
import '../database/app_database.dart';
import '../database/daos/outbox_dao.dart';
import '../database/daos/pending_attachment_dao.dart';
import '../database/daos/sdk_meta_dao.dart';
import '../database/sqlite_utils.dart';
import '../database/table_name.dart';
import '../models/doc_type_meta.dart';
import '../models/meta_resolver.dart';
import '../sync/idempotency_strategy.dart';
import '../sync/pull_engine.dart';
import '../sync/pull_page_fetcher.dart';
import '../sync/push_engine.dart';
import '../sync/sync_state.dart';
import '../sync/sync_state_notifier.dart';
import 'sync_controller.dart';

/// The L3 idempotency probe behind `PushEngine.serverLookupByUuid`: does the
/// server already hold the INSERT this device is about to repeat?
///
/// SPEC-0030 E1-D3/D4. Filters `mobile_uuid` and, when the signed-in user is
/// known, `owner`, so a lookup never adopts another user's record that
/// happens to carry the same uuid. Takes the oldest match, then fetches the
/// full doc by name so the write-back has `modified` and child rows (the bare
/// `get_list` row carries only `name`).
///
/// A [NetworkException] or a 5xx propagates: "could not ask" must not read as "not
/// there", or the engine would send the blind repeat POST the check exists to
/// stop. Any other failure reads as "not found" and the POST proceeds, with
/// the server's idempotent insert as the backstop.
@visibleForTesting
Future<Map<String, dynamic>?> lookupServerDocByUuid({
  required String doctype,
  required String mobileUuid,
  required String? owner,
  required Future<List<dynamic>> Function(
    String doctype, {
    List<List<dynamic>>? filters,
    String? orderBy,
  })
  list,
  required Future<Map<String, dynamic>> Function(String doctype, String name)
  getByName,
}) async {
  try {
    final rows = await list(
      doctype,
      filters: [
        ['mobile_uuid', '=', mobileUuid],
        if (owner != null && owner.isNotEmpty) ['owner', '=', owner],
      ],
      orderBy: 'creation asc',
    );
    if (rows.isEmpty) return null;
    final first = rows.first;
    final name = first is Map ? first['name']?.toString() : null;
    if (name == null || name.isEmpty) return null;
    return await getByName(doctype, name);
  } on NetworkException {
    rethrow;
  } on FrappeException catch (e) {
    // A 5xx is "could not ask" too (SPEC-0030 v1.1 M4): propagate it so the
    // engine backs off instead of POSTing.
    final status = e.statusCode ?? 0;
    if (status >= 500 && status < 600) rethrow;
    // ignore: avoid_print
    print(
      'SyncEngineBuilder.serverLookupByUuid: lookup failed for '
      '$doctype/$mobileUuid — $e',
    );
    return null;
  } catch (e, st) {
    // ignore: avoid_print
    print(
      'SyncEngineBuilder.serverLookupByUuid: lookup failed for '
      '$doctype/$mobileUuid — $e\n$st',
    );
    return null;
  }
}

/// Bundle of the engines + façade that `FrappeSDK` stashes after wiring.
class SyncEnginePack {
  final SyncStateNotifier notifier;
  final ConcurrencyPool pullPool;
  final ConcurrencyPool pushPool;
  final PushEngine pushEngine;
  final PullEngine pullEngine;
  final SyncController controller;

  const SyncEnginePack({
    required this.notifier,
    required this.pullPool,
    required this.pushPool,
    required this.pushEngine,
    required this.pullEngine,
    required this.controller,
  });
}

/// One-shot wiring helper. Pure-construction; no side effects beyond the
/// objects it returns.
class SyncEngineBuilder {
  static Future<SyncEnginePack> build({
    required AppDatabase database,
    required FrappeClient client,
    required MetaResolverFn metaResolver,
    required Future<Set<String>> Function() runPullFn,
    required Future<void> Function(String doctype, Map<String, dynamic> doc)
    applyServerDoc,
    required Future<void> Function(Set<String> doctypes) runPullForDoctypes,
    bool serverHasDedupHook = false,
    String? Function()? currentUser,
    int? concurrencyOverride,
    SyncStateNotifier? sharedNotifier,
    SchemaReconcilerFn? schemaReconciler,
  }) async {
    final notifier = sharedNotifier ?? SyncStateNotifier();
    final tier = await DeviceTier.detect(override: concurrencyOverride);
    final pullPool = ConcurrencyPool(maxConcurrent: tier);
    final pushPool = ConcurrencyPool(maxConcurrent: tier);

    final rawDb = database.rawDatabase;
    final outboxDao = OutboxDao(rawDb);
    final attachmentDao = PendingAttachmentDao(rawDb);
    final metaDao = database.doctypeMetaDao;

    // ----- HTTP send callback -----
    Future<Map<String, dynamic>> send(
      String method,
      Map<String, Object?> payload,
      String? serverName,
    ) async {
      final doctype = payload['doctype'] as String;
      switch (method) {
        case 'POST':
          return client.document.createDocument(
            doctype,
            Map<String, dynamic>.from(payload),
          );
        case 'PUT':
          return client.document.updateDocument(
            doctype,
            serverName!,
            Map<String, dynamic>.from(payload),
          );
        case 'SUBMIT':
          return client.document.submitDocument(doctype, serverName!);
        case 'CANCEL':
          return client.document.cancelDocument(doctype, serverName!);
        case 'DELETE':
          await client.document.deleteDocument(doctype, serverName!);
          return const <String, dynamic>{};
        default:
          throw StateError('SyncEngineBuilder.send: unknown method "$method"');
      }
    }

    // ----- serverFetcher -----
    Future<Map<String, dynamic>> serverFetcher(
      String doctype,
      String serverName,
    ) => client.doctype.getByName(doctype, serverName);

    // ----- serverLookupByUuid (L3 idempotency probe) -----
    Future<Map<String, dynamic>?> serverLookupByUuid(
      String doctype,
      String mobileUuid,
    ) => lookupServerDocByUuid(
      doctype: doctype,
      mobileUuid: mobileUuid,
      owner: currentUser?.call(),
      list: (dt, {filters, orderBy}) => client.doctype.list(
        dt,
        filters: filters,
        orderBy: orderBy,
        limitPageLength: 1,
      ),
      getByName: client.doctype.getByName,
    );

    // ----- attachment uploader -----
    Future<Map<String, dynamic>> attachmentUploader(
      File file, {
      String? doctype,
      String? docname,
      String? fileName,
      bool isPrivate = true,
    }) => client.attachment.uploadFile(
      file,
      fileName: fileName,
      doctype: doctype,
      docname: docname,
      isPrivate: isPrivate,
    );

    // ----- resolveServerName -----
    Future<String?> resolveServerName(
      String targetDoctype,
      String mobileUuid,
    ) => _resolveServerNameFor(rawDb, targetDoctype, mobileUuid);

    // ----- Per-doctype WriteQueue cache -----
    final writeQueueCache = <String, WriteQueue>{};
    WriteQueue writeQueueResolver(String doctype) {
      return writeQueueCache.putIfAbsent(
        doctype,
        () => WriteQueue(db: rawDb, doctype: doctype),
      );
    }

    final idempotencyStrategy = IdempotencyStrategy(
      serverHasDedupHook: serverHasDedupHook,
      onInitWarning: (msg) {
        // ignore: avoid_print
        print('IdempotencyStrategy: $msg');
      },
    );

    final pushEngine = PushEngine(
      db: rawDb,
      outboxDao: outboxDao,
      attachmentDao: attachmentDao,
      metaDao: metaDao,
      pool: pushPool,
      notifier: notifier,
      idempotencyStrategy: idempotencyStrategy,
      metaResolver: metaResolver,
      childMetaResolver: metaResolver,
      send: send,
      serverFetcher: serverFetcher,
      serverLookupByUuid: serverLookupByUuid,
      currentUser: currentUser,
      resolveServerName: resolveServerName,
      attachmentUploader: attachmentUploader,
      writeQueueResolver: writeQueueResolver,
    );

    // PullEngine is built but not auto-invoked. The list-http callback
    // wraps client.doctype.list; PullPageFetcher uses it when the engine
    // eventually runs.
    //
    // SWF-eligibility-empty (2026-06-02): when the parent has any
    // Table / Table MultiSelect field, the bare `frappe.client.get_list`
    // response returns child fields as CSV-of-names strings — NOT the
    // nested child rows PullApply needs. Without this branch, every
    // parent pulled via PullEngine (closure pull, _runUpgradeClosurePull,
    // forcePullAll) drops its children silently. SyncService's
    // _pullOneInternal already had this needsFullDoc check; this
    // mirrors it into the PullEngine callback path so the closure
    // pull no longer ships parents without their child tables.
    Future<bool> hasTableFields(String doctype) async {
      final raw = await metaDao.getMetaJson(doctype);
      if (raw == null || raw.isEmpty || raw == '{}') return false;
      try {
        final parsed = jsonDecode(raw) as Map<String, dynamic>;
        final meta = DocTypeMeta.fromJson(parsed);
        for (final f in meta.fields) {
          if (f.fieldtype == 'Table' || f.fieldtype == 'Table MultiSelect') {
            return true;
          }
        }
      } catch (_) {/* fall through to false */}
      return false;
    }

    Future<List<Map<String, dynamic>>> listHttp(
      String doctype,
      Map<String, Object?> params,
    ) async {
      final needsFullDoc = await hasTableFields(doctype);
      final result = needsFullDoc
          ? await client.doctype.listFullDocs(
              doctype,
              filters: (params['filters'] as List?)?.cast<List<dynamic>>(),
              orderBy: params['order_by'] as String?,
              limitPageLength: params['limit_page_length'] as int? ?? 500,
              limitStart: params['limit_start'] as int? ?? 0,
            )
          : await client.doctype.list(
              doctype,
              filters: (params['filters'] as List?)?.cast<List<dynamic>>(),
              fields: (params['fields'] as List?)?.cast<String>(),
              orderBy: params['order_by'] as String?,
              limitPageLength: params['limit_page_length'] as int? ?? 500,
              limitStart: params['limit_start'] as int? ?? 0,
            );
      return result
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
    }

    final pullEngine = PullEngine(
      db: rawDb,
      metaDao: metaDao,
      outboxDao: outboxDao,
      pool: pullPool,
      fetcher: PullPageFetcher(listHttp: listHttp),
      pageSize: 500,
      notifier: notifier,
      metaResolver: metaResolver,
      writeQueueResolver: writeQueueResolver,
      schemaReconciler: schemaReconciler,
      // Storm-breaker (D4). At the end of each pull round, decide what to do
      // with the doctypes that hard-403'd:
      //  - AUTH EVENT ⟺ any DENIED doctype is PROTECTED (a mobile-form entry
      //    point, or one that has ever synced rows). A session/auth problem
      //    can 403 a doctype the surveyor demonstrably could read before, so
      //    treating those 403s as permanent permission verdicts is what
      //    froze Member/geo masters until re-login. On an auth event we
      //    record ZERO skips for the whole round and surface an `auth` error.
      //  - Otherwise every denied doctype is unprotected by construction —
      //    a genuinely-restricted framework/system table — so record each as
      //    a skip-with-expiry (revisited after the TTL; a 200 clears it).
      onPermissionDeniedRound: (denied) async {
        if (denied.isEmpty) return;
        final protected = await metaDao.protectedPullDoctypes();
        final protectedHit = denied.intersection(protected);
        if (protectedHit.isNotEmpty) {
          // Name the offending doctypes so a field/QA log is diagnosable —
          // otherwise a perpetual auth event (e.g. a genuinely-revoked
          // previously-synced doctype) is undebuggable from the count alone.
          final names = (protectedHit.toList()..sort()).join(', ');
          notifier.recordLastError(
            SyncErrorSummary(
              code: 'auth',
              message:
                  '${protectedHit.length} previously-readable doctype(s) '
                  'returned 403 — session/auth problem: $names',
              at: DateTime.now().toUtc(),
            ),
          );
          return;
        }
        final dao = SdkMetaDao(rawDb);
        final now = DateTime.now().toUtc().millisecondsSinceEpoch;
        for (final dt in denied) {
          await dao.addSkippedDoctype(dt, deniedAtMs: now);
        }
      },
      // A doctype that fully drains with a 200 is readable now — clear any
      // stale skip row so a denied-then-granted doctype self-heals at once.
      onDoctypePullOk: (dt) => SdkMetaDao(rawDb).removeSkippedDoctype(dt),
    );

    Future<void> clearLocalConflict(String doctype, String mobileUuid) async {
      final tableName =
          await metaDao.getTableName(doctype) ??
          normalizeDoctypeTableName(doctype);
      // Flip to `synced` (not `dirty`) — the caller (resolveConflict's
      // empty-serverName branch) is about to delete the outbox row, so
      // there is no pending work to push. Setting `dirty` here would
      // leave the row visually stuck-unsynced with nothing in the
      // outbox to drive a push. The next user edit will re-route as
      // INSERT (server_name is still NULL) and enqueue a fresh outbox
      // row. PR#36 round-2 H2 fix.
      await rawDb.update(
        tableName,
        <String, Object?>{'sync_status': 'synced', 'sync_error': null},
        where: 'mobile_uuid = ? AND sync_status = ?',
        whereArgs: [mobileUuid, 'conflict'],
      );
    }

    final controller = SyncController(
      outboxDao: outboxDao,
      notifier: notifier,
      runPull: runPullFn,
      runPush: () => pushEngine.runOnce(),
      runPullForDoctypes: runPullForDoctypes,
      fetchSingleDoc: serverFetcher,
      applySingleDoc: applyServerDoc,
      resolveServerName: resolveServerName,
      clearLocalConflict: clearLocalConflict,
    );

    return SyncEnginePack(
      notifier: notifier,
      pullPool: pullPool,
      pushPool: pushPool,
      pushEngine: pushEngine,
      pullEngine: pullEngine,
      controller: controller,
    );
  }
}

/// Test seam — `_resolveServerNameFor` is private; expose via this thin
/// `@visibleForTesting` wrapper so the resolver's edge cases can be
/// exercised directly without driving a full PushEngine retry path.
@visibleForTesting
Future<String?> debugResolveServerNameFor(
  Database db,
  String targetDoctype,
  String mobileUuid,
) => _resolveServerNameFor(db, targetDoctype, mobileUuid);

/// Looks up a target doctype's `server_name` from its `docs__<target>`
/// row keyed by `mobile_uuid`. Returns null when:
///  - the per-doctype table has not been provisioned yet
///  - no row exists for the given uuid
///  - the row exists but `server_name` is NULL (the doc has not been pushed)
Future<String?> _resolveServerNameFor(
  Database db,
  String targetDoctype,
  String mobileUuid,
) async {
  final tableName = normalizeDoctypeTableName(targetDoctype);
  if (!await sqliteTableExists(db, tableName)) {
    if (kDebugMode) {
      debugPrint(
        '[DIAG resolveServerName] table_missing target=$targetDoctype '
        'table=$tableName uuid=$mobileUuid',
      );
    }
    return null;
  }
  // Diagnostic dump (debug builds only — the extra `SELECT *` would
  // double the query cost per resolve in release, and these `[DIAG …]`
  // lines would flood production logs on every resolve). Use SELECT *
  // so it works for both parent and child docs__ tables (child has
  // parent_uuid/idx, parent doesn't). Wrap in try/catch so a diag
  // failure never breaks the resolver. PR#36 round-2 M8.
  if (kDebugMode) {
    try {
      final allRows = await db.query(
        tableName,
        where: 'mobile_uuid = ?',
        whereArgs: [mobileUuid],
      );
      final summary = allRows
          .map(
            (r) => {
              'mobile_uuid': r['mobile_uuid'],
              'server_name': r['server_name'],
              if (r.containsKey('parent_uuid')) 'parent_uuid': r['parent_uuid'],
              if (r.containsKey('parentfield')) 'parentfield': r['parentfield'],
              if (r.containsKey('idx')) 'idx': r['idx'],
              if (r.containsKey('sync_status')) 'sync_status': r['sync_status'],
            },
          )
          .toList();
      debugPrint(
        '[DIAG resolveServerName] target=$targetDoctype uuid=$mobileUuid '
        'matchingRows=${allRows.length} rows=$summary',
      );
    } catch (e, st) {
      debugPrint(
        '[DIAG resolveServerName] dump_failed target=$targetDoctype '
        'uuid=$mobileUuid err=$e\n$st',
      );
    }
  }
  final rows = await db.query(
    tableName,
    columns: ['server_name'],
    where: 'mobile_uuid = ? AND server_name IS NOT NULL',
    whereArgs: [mobileUuid],
    limit: 1,
  );
  if (rows.isEmpty) {
    if (kDebugMode) {
      debugPrint(
        '[DIAG resolveServerName] returning_null target=$targetDoctype '
        'uuid=$mobileUuid (no row with non-null server_name)',
      );
    }
    return null;
  }
  final result = rows.first['server_name'] as String?;
  if (kDebugMode) {
    debugPrint(
      '[DIAG resolveServerName] resolved target=$targetDoctype '
      'uuid=$mobileUuid → $result',
    );
  }
  return result;
}
