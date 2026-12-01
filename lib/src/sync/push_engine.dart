import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import '../api/exceptions.dart';
import '../concurrency/concurrency_pool.dart';
import '../concurrency/write_queue.dart';
import '../database/daos/doctype_meta_dao.dart';
import '../database/daos/outbox_dao.dart';
import '../database/daos/pending_attachment_dao.dart';
import '../database/sqlite_utils.dart';
import '../database/table_name.dart';
import '../models/doc_type_meta.dart';
import '../models/meta_resolver.dart';
import '../models/outbox_row.dart';
import 'attachment_pipeline.dart';
import 'child_table_info.dart';
import 'idempotency_strategy.dart';
import 'payload_assembler.dart';
import 'push_error.dart';
import 'response_writeback.dart';
import 'sync_state_notifier.dart';
import 'tier_computer.dart';
import 'three_way_merge.dart';
import 'uuid_rewriter.dart';

/// Sends a push request. [method] is one of POST / PUT / SUBMIT / CANCEL /
/// DELETE — the consumer maps it to the right Frappe endpoint. [payload]
/// is fully-prepared (children nested, UUIDs rewritten, attachments
/// inlined). [serverName] is null for INSERT and the server name for the
/// rest.
typedef PushHttpSendFn =
    Future<Map<String, dynamic>> Function(
      String method,
      Map<String, Object?> payload,
      String? serverName,
    );

/// Fetches the current server snapshot of a doc — used by the
/// TimestampMismatch auto-merge path, and by L1/L2 idempotency recovery
/// after a `DuplicateEntryError`.
typedef PushServerFetchFn =
    Future<Map<String, dynamic>> Function(String doctype, String serverName);

/// L3 idempotency lookup: GET keyed on `mobile_uuid`. Returns the
/// existing doc (with at least `name` + `modified`) if the server
/// already has a row for [mobileUuid], or null otherwise. Spec §5.7 L3.
///
/// Required only when stock Frappe is in play (no `autoname=field:mobile_uuid`,
/// no `before_insert` dedup hook). When unset, INSERT retries against
/// stock Frappe may duplicate on flaky networks — IdempotencyStrategy's
/// init warning surfaces this risk.
typedef PushServerLookupByUuidFn =
    Future<Map<String, dynamic>?> Function(String doctype, String mobileUuid);

/// Top-level orchestrator for the offline-first push path. Spec §5.2.
///
/// Pipeline per outbox row:
///   1. Upload pending attachments (AttachmentPipeline).
///   2. Assemble the payload (PayloadAssembler → UuidRewriter).
///   3. Inline `pending:<id>` attachment markers.
///   4. Dispatch via [send]; retry on transient network errors.
///   5. On success → ResponseWriteback (parent + children + outbox done).
///
/// Error matrix:
/// - `NetworkError` / `TimeoutError`: retry with backoff (default 2s/5s/10s);
///   final terminal failure → `outbox.markFailed`.
/// - `TimestampMismatchError`: refetch server snapshot via [serverFetcher],
///   ThreeWayMerge against ours and the outbox payload's base, persist
///   merged values, retry the row exactly once. Exhausted → `markConflict`.
/// - `LinkExistsError` (DELETE): `markFailed` with structured JSON.
/// - `BlockedByUpstream`: `markBlocked`. An unsynced-Link-parent block is
///   released at the start of every run (`releaseBlockedByUpstream`); an
///   attachment-upload block waits for a user retry.
/// - `ServerRejection` (permission/validation/mandatory): `markFailed`
///   with the corresponding ErrorCode.
class PushEngine {
  final Database db;
  final OutboxDao outboxDao;
  final PendingAttachmentDao attachmentDao;
  final DoctypeMetaDao metaDao;
  final ConcurrencyPool pool;
  final SyncStateNotifier notifier;
  final IdempotencyStrategy idempotencyStrategy;
  final MetaResolverFn metaResolver;
  final MetaResolverFn childMetaResolver;
  final PushHttpSendFn send;
  final PushServerFetchFn serverFetcher;
  final PushServerLookupByUuidFn? serverLookupByUuid;

  /// The signed-in user, when known (§8.9): a TimestampMismatch is only our
  /// own lost write when the server's last writer is us.
  final String? Function()? currentUser;
  final ResolveServerNameFn resolveServerName;
  final AttachmentUploadFn attachmentUploader;
  final DependenciesForRowFn dependencyScanner;
  final List<Duration> attachmentBackoff;
  final List<Duration> networkBackoff;

  /// Max number of automatic requeue attempts for a transient-failed outbox
  /// row (NETWORK / TIMEOUT / AUTH / UNKNOWN) before it stays `failed` until
  /// a user-initiated retry (which resets the counter). Tests tighten this;
  /// production uses the default of 5.
  final int maxAutoRetryAttempts;

  /// Optional. When provided, every parent-side write (response writeback,
  /// auto-merge persist) is routed through the [WriteQueue] for that
  /// doctype — providing per-doctype serialisation across pull and push
  /// activity and batched fsyncs across consecutive writes. When null,
  /// each write opens its own `db.transaction(...)` directly (simpler,
  /// fine for tests and small datasets).
  final WriteQueueResolver? writeQueueResolver;

  /// Lazy cache of per-doctype WriteQueue instances. Created on first use
  /// when [writeQueueResolver] is non-null.
  final Map<String, WriteQueue> _writeQueues = {};

  PushEngine({
    required this.db,
    required this.outboxDao,
    required this.attachmentDao,
    required this.metaDao,
    required this.pool,
    required this.notifier,
    required this.idempotencyStrategy,
    required this.metaResolver,
    required this.childMetaResolver,
    required this.send,
    required this.serverFetcher,
    this.serverLookupByUuid,
    this.currentUser,
    required this.resolveServerName,
    required this.attachmentUploader,
    DependenciesForRowFn? dependencyScanner,
    this.writeQueueResolver,
    this.maxAutoRetryAttempts = 5,
    this.attachmentBackoff = const [
      Duration(seconds: 2),
      Duration(seconds: 5),
      Duration(seconds: 10),
    ],
    this.networkBackoff = const [
      Duration(seconds: 2),
      Duration(seconds: 5),
      Duration(seconds: 10),
    ],
  }) : dependencyScanner = dependencyScanner ?? _defaultDependencyScanner;

  /// Drains the outbox once. Call this on user save (debounced), on
  /// connectivity restore, on app resume, or via SyncController.syncNow().
  Future<void> runOnce() async {
    notifier.value = notifier.value.copyWith(isPushing: true);
    try {
      // Resume any in_flight rows left over from a crash mid-dispatch.
      await outboxDao.resetInFlightToPending();

      // Supersede pass — for any (doctype, mobile_uuid, operation) tuple
      // with both a `failed` row AND a newer `pending` row, delete the
      // older failed row directly. Keeps the outbox a true pending-work-
      // only table (Invariant 2) and avoids a redundant retry that the
      // newer pending row already covers.
      await db.execute('''
        DELETE FROM outbox
         WHERE id IN (
           SELECT older.id
             FROM outbox older
             JOIN outbox newer
               ON older.doctype     = newer.doctype
              AND older.mobile_uuid = newer.mobile_uuid
              AND older.operation   = newer.operation
              AND older.state       = '${OutboxState.failed.wireName}'
              AND newer.state       = '${OutboxState.pending.wireName}'
              AND older.created_at  < newer.created_at
         )
      ''');

      // Auto-requeue transient failures (NETWORK / TIMEOUT / AUTH / UNKNOWN
      // under the attempt cap) so field devices recover without a manual
      // retry. Runs AFTER the supersede pass so a superseded `failed` row is
      // deleted first and never becomes a second pending row (double-dispatch).
      await outboxDao.resetTransientFailedToPending(
        maxAttempts: maxAutoRetryAttempts,
      );

      // Release rows blocked only by a then-unsynced Link parent so they run
      // in their tier after the parent; an unsynced parent re-blocks them.
      await outboxDao.releaseBlockedByUpstream();

      final pending = await outboxDao.findByState(OutboxState.pending);
      if (pending.isEmpty) return;

      // Precompute real dependencies by scanning each pending row's
      // `docs__<doctype>` mirror (+ children) for `<field>__is_local=1`
      // Link values. Without this the default scanner returns `[]`
      // (no `payload` column on outbox), and TierComputer collapses
      // every row into tier 0 — racing parent INSERTs against dependent
      // child INSERTs whose UuidRewriter then sees the parent's
      // `server_name` as still-null and throws BlockedByUpstream.
      final depsByRowId = <int, List<String>>{};
      for (final row in pending) {
        depsByRowId[row.id] = await _scanLocalDepsFor(row);
      }

      final tiers = TierComputer.compute(
        rows: pending,
        dependenciesForRow: (r) => depsByRowId[r.id] ?? dependencyScanner(r),
      );

      for (final tier in tiers) {
        await Future.wait(
          tier.map((r) => pool.submit<void>(() => _process(r))),
        );
      }
    } finally {
      notifier.value = notifier.value.copyWith(isPushing: false);
    }
  }

  Future<void> _process(OutboxRow row, {bool mergeAttempted = false}) async {
    await outboxDao.markInFlight(row.id);
    try {
      final dispatched = await _dispatchOnce(row);
      final adoptedOver = dispatched.adoptedOver;
      if (adoptedOver != null &&
          await _adoptedDiffers(row, adoptedOver, dispatched.response)) {
        await _linkAndSendLocal(row, dispatched.response, mergeAttempted);
        return;
      }
      await _writeBack(row, dispatched.response);
    } on TimestampMismatchError catch (e) {
      // `mergeAttempted` breaks the merge-retry recursion: the slim
      // outbox no longer carries `retry_count`, so a counter-based guard
      // would always see 0 and recurse unbounded. The flag is local to
      // this dispatch chain; a user re-save would clear it because the
      // next dispatch starts from a fresh `runOnce` drain.
      if (!mergeAttempted) {
        await _autoMergeAndRetry(row, e);
      } else {
        await outboxDao.markConflict(row.id, errorMessage: e.message);
      }
    } on LinkExistsError catch (e) {
      await outboxDao.markFailed(
        row.id,
        errorCode: ErrorCode.LINK_EXISTS,
        errorMessage: e.asJsonString(),
      );
    } on BlockedByUpstream catch (e) {
      await outboxDao.markBlocked(row.id, reason: e.message);
    } on DuplicateEntryError catch (e) {
      // A duplicate that names mobile_uuid: the server already holds this
      // record and the existing row could not be found to link to (owned by
      // someone else, or not listable). Re-sending hits the same refusal, so
      // it is VALIDATION, outside the auto-retry budget (SPEC-0030 E2-D3).
      // Any other clash, such as a naming-series `name` collision, committed
      // nothing and can succeed on a retry, so it stays UNKNOWN (v1.1 M3).
      await outboxDao.markFailed(
        row.id,
        errorCode: e.namesMobileUuid ? ErrorCode.VALIDATION : ErrorCode.UNKNOWN,
        errorMessage: e.namesMobileUuid
            ? 'The server already holds this record but it could not be '
                  'linked (${e.message})'
            : e.message,
      );
    } on LocalServerNameClash catch (e) {
      // Adopting the server row would collide with a pulled copy that has
      // unsent edits of its own. Never delete those edits; surface it.
      await outboxDao.markConflict(row.id, errorMessage: e.message);
    } on NetworkError catch (e) {
      await outboxDao.markFailed(
        row.id,
        errorCode: ErrorCode.NETWORK,
        errorMessage: e.message,
      );
    } on TimeoutError catch (e) {
      await outboxDao.markFailed(
        row.id,
        errorCode: ErrorCode.TIMEOUT,
        errorMessage: e.message,
      );
    } on AuthError catch (e) {
      // 401 mid-push: session expired. Transient — auto-requeued by the
      // next `runOnce` once Fix A's single-flight refresh restores the bearer.
      await outboxDao.markFailed(
        row.id,
        errorCode: ErrorCode.AUTH,
        errorMessage: e.message,
      );
    } on ServerRejection catch (e) {
      await outboxDao.markFailed(
        row.id,
        errorCode: e.toErrorCode(),
        errorMessage: e.message,
      );
    } catch (e, st) {
      debugPrint(
        'PushEngine: row(${row.id}, ${row.doctype}/${row.mobileUuid}) failed with unknown error — $e\n$st',
      );
      await outboxDao.markFailed(
        row.id,
        errorCode: ErrorCode.UNKNOWN,
        errorMessage: '$e',
      );
    }
  }

  /// Builds payload and dispatches a single attempt with network-retry.
  /// Returns the server response on success; throws push errors otherwise.
  ///
  /// Idempotency handling — Spec §5.7. INSERT only:
  /// - L1 (autoname=field:mobile_uuid): server `name == mobile_uuid`. On
  ///   `DuplicateEntryError`, fetch via `serverFetcher(doctype, mobileUuid)`
  ///   and treat as success.
  /// - L2 (consumer's `before_insert` dedup hook): error carries the
  ///   existing server name; fetch by it.
  /// - L3 (stock Frappe): before each retry on a network-class failure,
  ///   GET keyed on `mobile_uuid`. If a row comes back, the original POST
  ///   succeeded — adopt the response without retrying.
  ///
  /// UPDATE / SUBMIT / CANCEL / DELETE are naturally idempotent in
  /// Frappe (UPDATE via `check_if_latest`; SUBMIT/CANCEL via
  /// "already submitted/cancelled" errors; DELETE 404 ≈ already gone) and
  /// don't trigger any of these branches.
  Future<_Dispatched> _dispatchOnce(OutboxRow row) async {
    final meta = await metaResolver(row.doctype);
    // L1/L2/L3 selection — caches per-session per-doctype + emits
    // init warning on first L3 doctype lacking mobile_uuid.
    final decision = idempotencyStrategy.pick(meta);

    final attachments = AttachmentPipeline(
      dao: attachmentDao,
      uploader: attachmentUploader,
      backoff: attachmentBackoff,
    );
    final uploaded = await attachments.uploadPendingForTopParent(
      row.mobileUuid,
    );

    final childMetas = await _childMetasFor(meta);
    final parentTable =
        await metaDao.getTableName(row.doctype) ??
        normalizeDoctypeTableName(row.doctype);

    // Read the per-doc snapshot — it's the canonical source of truth for
    // server_name and retry counters. The slim outbox no longer carries
    // these; they live on `docs__<doctype>` (retirement Phase 1).
    final docRows = await db.query(
      parentTable,
      columns: ['server_name', 'sync_attempts'],
      where: 'mobile_uuid = ?',
      whereArgs: [row.mobileUuid],
      limit: 1,
    );
    final docRow = docRows.isEmpty ? const <String, Object?>{} : docRows.first;
    final docServerName = docRow['server_name'] as String?;
    final docRetryCount = (docRow['sync_attempts'] as int?) ?? 0;

    // Bump retry counter + last_attempt_at on each attempt.
    await db.update(
      parentTable,
      <String, Object?>{
        'sync_attempts': docRetryCount + 1,
        'last_attempt_at': DateTime.now().toUtc().millisecondsSinceEpoch,
      },
      where: 'mobile_uuid = ?',
      whereArgs: [row.mobileUuid],
    );

    var payload = await PayloadAssembler.assemble(
      db: db,
      row: row,
      parentMeta: meta,
      parentTable: parentTable,
      childMetasByFieldname: childMetas,
      resolveServerName: resolveServerName,
    );
    payload = AttachmentPipeline.inlinePayload(payload, resolved: uploaded);

    final method = _methodFor(row.operation);
    final isInsert = row.operation == OutboxOperation.insert;

    // A previous drain (or the app's own re-queue, or a user Retry) already
    // dispatched this INSERT and never learned the outcome: no server_name was
    // written back. Its first attempt in THIS drain is a repeat POST too, so
    // it gets the same check as an in-drain retry. Before SPEC-0030 E1 the
    // check ran only for attempt > 0, and every cross-drain repeat POSTed
    // blind — the source of the duplicate Scheme Applications on prod.
    final mayRepeatEarlierPost =
        docRetryCount > 0 && (docServerName == null || docServerName.isEmpty);

    Object? lastTransient;
    for (var attempt = 0; attempt <= networkBackoff.length; attempt++) {
      // L3 pre-retry GET, INSERT only: before a POST that may repeat one the
      // server already committed (an in-drain retry after a network-class
      // failure, or the first attempt of a re-queued row). If the server has
      // a row keyed on mobile_uuid, adopt it and do not POST again.
      final mayHaveCommitted = attempt > 0
          ? (lastTransient is NetworkError || lastTransient is TimeoutError)
          : mayRepeatEarlierPost;
      if (isInsert &&
          mayHaveCommitted &&
          decision.level == IdempotencyLevel.preRetryGetCheck &&
          serverLookupByUuid != null) {
        try {
          final existing = await _lookupByUuid(row);
          if (existing != null) {
            return _Dispatched(existing, adoptedOver: payload);
          }
        } on NetworkError catch (e) {
          // The check itself could not reach the server. POSTing anyway is
          // exactly the blind repeat this check exists to stop, so count the
          // attempt as transient and back off (SPEC-0030 E1-D4).
          lastTransient = e;
          if (attempt < networkBackoff.length) {
            await Future<void>.delayed(networkBackoff[attempt]);
          }
          continue;
        } on TimeoutError catch (e) {
          lastTransient = e;
          if (attempt < networkBackoff.length) {
            await Future<void>.delayed(networkBackoff[attempt]);
          }
          continue;
        }
      }

      try {
        return _Dispatched(
          await _sendTranslated(method, payload, docServerName),
        );
      } on DuplicateEntryError catch (e) {
        if (!isInsert) rethrow;
        return _Dispatched(
          await _resolveDuplicate(row, decision, e),
          adoptedOver: payload,
        );
      } on NetworkError catch (e) {
        lastTransient = e;
      } on TimeoutError catch (e) {
        lastTransient = e;
      }
      if (attempt < networkBackoff.length) {
        await Future<void>.delayed(networkBackoff[attempt]);
      }
    }
    // Re-raise the last transient so the caller's catch-block records it.
    if (lastTransient is NetworkError) throw lastTransient;
    if (lastTransient is TimeoutError) throw lastTransient;
    throw NetworkError(message: 'unknown network failure');
  }

  /// Calls the consumer's [send] and translates any raw [FrappeException]
  /// into the [PushError] the dispatch loop / `_process` matrix understands
  /// (F-B1). A translated [NetworkError] / [TimeoutError] is re-caught by the
  /// same loop's `on NetworkError` / `on TimeoutError` clause so in-loop
  /// backoff retry is preserved; other push errors propagate to `_process`.
  /// [PushError]s thrown directly by [send] (test fakes, assembler) pass
  /// through untouched — they are not [FrappeException]s.
  Future<Map<String, dynamic>> _sendTranslated(
    String method,
    Map<String, Object?> payload,
    String? serverName,
  ) async {
    try {
      return await send(method, payload, serverName);
    } on FrappeException catch (e) {
      throw translateFrappeException(e);
    }
  }

  /// Recovers from a `DuplicateEntryError` on INSERT by fetching the
  /// existing server doc (Spec §5.7 L1/L2). Returns a synthetic "success"
  /// response so the caller writes back as if the original POST committed.
  Future<Map<String, dynamic>> _resolveDuplicate(
    OutboxRow row,
    IdempotencyDecision decision,
    DuplicateEntryError err,
  ) async {
    if (err.existingName != null) {
      // L2 with existing name in the exception body.
      return await serverFetcher(row.doctype, err.existingName!);
    }
    if (decision.level == IdempotencyLevel.userSetNaming) {
      // L1: name == mobile_uuid by definition, so this clash IS the uuid.
      // If the existing row cannot be fetched (not ours, not readable), a
      // re-send hits the same clash: mark it final rather than spend the
      // auto-retry budget on it (SPEC-0030 v1.2). A fetch that failed for
      // a reason unrelated to the row stays out of VALIDATION (v1.3): a
      // network failure or a 5xx is transient, as on the lookup (M4), and a
      // 401/403 is a session problem, so AUTH.
      try {
        return await serverFetcher(row.doctype, row.mobileUuid);
      } on FrappeException catch (e) {
        if (e is AuthException) throw AuthError(message: e.message);
        final translated = translateFrappeException(e);
        if (translated is NetworkError || translated is TimeoutError) {
          throw translated;
        }
        final status = e.statusCode ?? 0;
        if (status >= 500 && status < 600) {
          throw NetworkError(message: 'fetch failed: ${e.message} ($status)');
        }
        throw DuplicateEntryError(
          existingName: err.existingName,
          namesMobileUuid: true,
        );
      }
    }
    // Fallback: error didn't carry the name and we're not in L1. Try the
    // mobile_uuid lookup if the consumer wired it; otherwise re-raise so
    // the row goes to `failed` and the user can decide.
    if (serverLookupByUuid != null) {
      final existing = await _lookupByUuid(row);
      if (existing != null) return existing;
    }
    throw err;
  }

  /// Runs [serverLookupByUuid], translating a raw [FrappeException] so a
  /// network-class failure surfaces as [NetworkError] / [TimeoutError] (the
  /// caller must not treat "could not ask" as "not there"). Any other
  /// failure — a permission refusal, an unknown field — reads as "not
  /// found": the POST then proceeds and the server's idempotent insert is the
  /// backstop (SPEC-0030 §2).
  Future<Map<String, dynamic>?> _lookupByUuid(OutboxRow row) async {
    try {
      return await serverLookupByUuid!(row.doctype, row.mobileUuid);
    } on FrappeException catch (e) {
      final translated = translateFrappeException(e);
      if (translated is NetworkError || translated is TimeoutError) {
        throw translated;
      }
      // A 5xx (502/503/504 from a gateway or a struggling worker) means the
      // server could not answer, not that the row is absent. Reading it as
      // "not found" sent the blind POST this check exists to stop
      // (SPEC-0030 v1.1 M4).
      final status = e.statusCode ?? 0;
      if (status >= 500 && status < 600) {
        throw NetworkError(message: 'lookup failed: ${e.message} ($status)');
      }
      return null;
    }
  }

  /// [serverFetcher] for the post-417 check: a [FrappeException] is
  /// translated, so a transient failure surfaces as [NetworkError] /
  /// [TimeoutError] / [AuthError]; any other failure returns null (the caller
  /// then takes the pre-v1.7 path).
  Future<Map<String, dynamic>?> _refetchAfterMismatch(
    String doctype,
    String serverName,
  ) async {
    try {
      return await serverFetcher(doctype, serverName);
    } on FrappeException catch (e) {
      final translated = translateFrappeException(e);
      if (translated is NetworkError ||
          translated is TimeoutError ||
          translated is AuthError) {
        throw translated;
      }
      return null;
    } on NetworkError {
      rethrow;
    } on TimeoutError {
      rethrow;
    } on AuthError {
      rethrow;
    } catch (e) {
      debugPrint('PushEngine: post-417 refetch failed — $e');
      return null;
    }
  }

  /// Whether [fresh] is our own write whose reply was lost (§8.9): the last
  /// writer is us (when both are known) and every field we send non-empty
  /// matches. A field we send empty (null, "", or 0 on a number/Check) is
  /// skipped: the server may fill it on save (e.g. the Member mirror fills an
  /// empty one), so a server value there is not someone else's edit. A failure
  /// to build or compare counts as "not landed", the safe direction.
  Future<bool> _ownWriteLandedSafely(
    OutboxRow row,
    Map<String, dynamic> fresh,
  ) async {
    try {
      final me = currentUser?.call();
      final lastWriter = fresh['modified_by']?.toString();
      if (me != null &&
          me.isNotEmpty &&
          lastWriter != null &&
          lastWriter.isNotEmpty &&
          lastWriter.toLowerCase() != me.toLowerCase()) {
        return false;
      }
      final meta = await metaResolver(row.doctype);
      final numeric = numericFieldnamesOf(meta);
      final payload = await _outboundPayload(row);
      // Base-aware (ca review of eb3dda8): with a pre-edit snapshot, a field
      // sent empty is skipped only when it was empty in the base too (the
      // server may have filled it). One the user cleared since the base stays
      // in the compare, so it differs and goes to the merge, which re-sends
      // the clear. Without a base every sent-empty field is skipped (the
      // accepted residual, §8.9).
      final base = await _pushBase(row);
      bool skip(String key, Object? value) {
        final isNumeric = numeric.contains(key);
        if (!_sentEmpty(value, numeric: isNumeric)) return false;
        if (base == null) return true;
        return _sentEmpty(base[key], numeric: isNumeric);
      }

      final sent = <String, Object?>{
        for (final e in payload.entries)
          if (!skip(e.key, e.value)) e.key: e.value,
      };
      return !await _adoptedDiffers(row, sent, fresh);
    } catch (e) {
      debugPrint('PushEngine: post-417 compare failed — $e');
      return false;
    }
  }

  /// The row's `push_base_payload` (pre-edit snapshot), or null.
  Future<Map<String, Object?>?> _pushBase(OutboxRow row) async {
    final parentTable =
        await metaDao.getTableName(row.doctype) ??
        normalizeDoctypeTableName(row.doctype);
    final rows = await db.query(
      parentTable,
      columns: ['push_base_payload'],
      where: 'mobile_uuid = ?',
      whereArgs: [row.mobileUuid],
      limit: 1,
    );
    final raw = rows.isEmpty
        ? null
        : rows.first['push_base_payload'] as String?;
    if (raw == null || raw.isEmpty) return null;
    return Map<String, Object?>.from(jsonDecode(raw) as Map);
  }

  static bool _sentEmpty(Object? v, {required bool numeric}) {
    if (v == null) return true;
    if (v is String && v.isEmpty) return true;
    if (numeric && (v == 0 || v == false || v == '0')) return true;
    return false;
  }

  /// The payload [_dispatchOnce] would send for [row] now, for comparing with
  /// the server (§8.9). Pending attachment markers are left as they are: a
  /// marker never equals a server URL, which errs towards "differs".
  Future<Map<String, Object?>> _outboundPayload(OutboxRow row) async {
    final meta = await metaResolver(row.doctype);
    final childMetas = await _childMetasFor(meta);
    final parentTable =
        await metaDao.getTableName(row.doctype) ??
        normalizeDoctypeTableName(row.doctype);
    return PayloadAssembler.assemble(
      db: db,
      row: row,
      parentMeta: meta,
      parentTable: parentTable,
      childMetasByFieldname: childMetas,
      resolveServerName: resolveServerName,
    );
  }

  /// [adoptedDiffersFromLocal] with the numeric fields taken from the
  /// doctype meta and each child table's meta (SPEC-0030 v1.6).
  Future<bool> _adoptedDiffers(
    OutboxRow row,
    Map<String, Object?> payload,
    Map<String, dynamic> server,
  ) async {
    final meta = await metaResolver(row.doctype);
    final childMetas = await _childMetasFor(meta);
    return adoptedDiffersFromLocal(
      payload,
      server,
      numericFields: numericFieldnamesOf(meta),
      childNumericFields: {
        for (final e in childMetas.entries)
          e.key: numericFieldnamesOf(e.value.meta),
      },
    );
  }

  /// Links the record to the server row it was just adopted into, keeping
  /// the local values, and sends them as an UPDATE of that row.
  ///
  /// An adoption means the earlier POST committed with its reply lost. The
  /// surveyor may have edited since (the INSERT outbox row is only re-armed
  /// by a save), so the server row can hold an older version than the phone.
  /// Writing it back as `synced` would mean the edit is never sent (SPEC-0030
  /// v1.4). Instead the row takes `server_name` and the server's `modified`
  /// (so the PUT passes `check_if_latest`), stays `dirty`, and its outbox row
  /// becomes an UPDATE that is dispatched at once. If that PUT fails, the
  /// UPDATE stays queued against the linked row; it can never become a blind
  /// POST, because the row now has a `server_name`.
  Future<void> _linkAndSendLocal(
    OutboxRow row,
    Map<String, dynamic> adopted,
    bool mergeAttempted,
  ) async {
    final serverName = (adopted['name'] ?? adopted['docname'])?.toString();
    if (serverName == null || serverName.isEmpty) {
      throw ServerRejection(
        status: 0,
        rawBody: 'Adopted server doc missing both "name" and "docname"',
      );
    }
    final serverModified = adopted['modified']?.toString();
    final meta = await metaResolver(row.doctype);
    final childMetas = await _childMetasFor(meta);
    final childTables = [
      for (final c in childMetas.values) normalizeDoctypeTableName(c.doctype),
    ];
    final parentTable =
        await metaDao.getTableName(row.doctype) ??
        normalizeDoctypeTableName(row.doctype);

    Future<void> apply(Transaction txn) async {
      await ResponseWriteback.foldPulledCopy(
        txn: txn,
        row: row,
        parentTable: parentTable,
        childTables: childTables,
        serverName: serverName,
      );
      await txn.update(
        parentTable,
        <String, Object?>{
          'server_name': serverName,
          if (serverModified != null && serverModified.isNotEmpty)
            'modified': serverModified,
          'sync_status': 'dirty',
        },
        where: 'mobile_uuid = ?',
        whereArgs: [row.mobileUuid],
      );
      // Straight to in_flight, as in _autoMergeAndRetry: a concurrent drain
      // must not see it pending and double-dispatch it.
      await txn.update(
        'outbox',
        <String, Object?>{
          'operation': OutboxOperation.update.wireName,
          'state': OutboxState.inFlight.wireName,
        },
        where: 'id = ?',
        whereArgs: [row.id],
      );
    }

    if (writeQueueResolver != null) {
      final wq = _writeQueues.putIfAbsent(
        row.doctype,
        () => writeQueueResolver!(row.doctype),
      );
      await wq.submit<void>(apply);
    } else {
      await db.transaction(apply);
    }

    final updated = await outboxDao.findById(row.id);
    if (updated != null) {
      await _process(updated, mergeAttempted: mergeAttempted);
    }
  }

  Future<void> _writeBack(OutboxRow row, Map<String, dynamic> response) async {
    final meta = await metaResolver(row.doctype);
    final childMetas = await _childMetasFor(meta);
    final childTablesByFieldname = <String, String>{};
    for (final entry in childMetas.entries) {
      childTablesByFieldname[entry.key] = normalizeDoctypeTableName(
        entry.value.doctype,
      );
    }
    final parentTable =
        await metaDao.getTableName(row.doctype) ??
        normalizeDoctypeTableName(row.doctype);
    if (writeQueueResolver != null) {
      final wq = _writeQueues.putIfAbsent(
        row.doctype,
        () => writeQueueResolver!(row.doctype),
      );
      await wq.submit<void>((txn) async {
        await ResponseWriteback.applyInTxn(
          txn: txn,
          row: row,
          parentTable: parentTable,
          childTablesByFieldname: childTablesByFieldname,
          response: response,
        );
      });
    } else {
      await ResponseWriteback.apply(
        db: db,
        row: row,
        parentTable: parentTable,
        childTablesByFieldname: childTablesByFieldname,
        response: response,
      );
    }
  }

  Future<void> _autoMergeAndRetry(
    OutboxRow row,
    TimestampMismatchError err,
  ) async {
    final parentTable =
        await metaDao.getTableName(row.doctype) ??
        normalizeDoctypeTableName(row.doctype);
    final currentRows = await db.query(
      parentTable,
      where: 'mobile_uuid = ?',
      whereArgs: [row.mobileUuid],
      limit: 1,
    );
    if (currentRows.isEmpty) {
      await outboxDao.markConflict(
        row.id,
        errorMessage: 'TimestampMismatch with no docs__ row to merge into',
      );
      return;
    }
    final currentRow = currentRows.first;
    final docServerName = currentRow['server_name'] as String?;
    if (docServerName == null) {
      await outboxDao.markConflict(
        row.id,
        errorMessage: 'TimestampMismatch on a row with no server_name',
      );
      return;
    }
    // Base for ThreeWayMerge: the pre-edit snapshot captured by
    // OfflineRepository.saveDocument and stored on docs__.push_base_payload.
    // Without it, the merge cannot distinguish "user left null" from
    // "user explicitly cleared" — every null field would silently fall
    // to the server value and a legacy row with many null columns would
    // lose the user's actual edits. Safer: surface to the user as a
    // conflict (Spec §5.5 — review item #6 claim 2).
    // v1.7 (§8.9): first ask whether our write already landed. A PUT whose
    // reply was lost commits on the server and moves its `modified`, so the
    // retry carrying the old `modified` collides with our OWN write. When the
    // server now holds exactly what we send, take its copy and stop.
    //
    // The refetch runs inside `_process`'s TimestampMismatch handler, where a
    // throw would escape `_process` and abort the whole drain (ca, v1.7
    // review). A network, timeout or auth failure is marked transient, as a
    // failed send is; any other failure falls back to the pre-v1.7 path.
    final Map<String, dynamic>? fresh;
    try {
      fresh = await _refetchAfterMismatch(row.doctype, docServerName);
    } on NetworkError catch (e) {
      await outboxDao.markFailed(
        row.id,
        errorCode: ErrorCode.NETWORK,
        errorMessage: e.message,
      );
      return;
    } on TimeoutError catch (e) {
      await outboxDao.markFailed(
        row.id,
        errorCode: ErrorCode.TIMEOUT,
        errorMessage: e.message,
      );
      return;
    } on AuthError catch (e) {
      await outboxDao.markFailed(
        row.id,
        errorCode: ErrorCode.AUTH,
        errorMessage: e.message,
      );
      return;
    }
    if (fresh != null && await _ownWriteLandedSafely(row, fresh)) {
      await _writeBack(row, fresh);
      return;
    }
    final basePayload = currentRow['push_base_payload'] as String?;
    if (basePayload == null || basePayload.isEmpty || fresh == null) {
      await outboxDao.markConflict(
        row.id,
        errorMessage:
            'TimestampMismatch with no push_base_payload — manual resolution required',
      );
      return;
    }
    final base = Map<String, Object?>.from(jsonDecode(basePayload) as Map);
    final merged = ThreeWayMerge.mergeFields(
      base: base,
      ours: Map<String, Object?>.from(currentRow),
      theirs: Map<String, Object?>.from(fresh),
    );

    // Persist merged values + the server's modified into the local row.
    // The merged map may contain server-only keys (`name`, `creation`,
    // `owner`, etc.) that aren't columns on `docs__<doctype>` — filter
    // against the actual table schema to avoid SQLITE_ERROR.
    final tableCols = (await db.rawQuery(
      'PRAGMA table_info($parentTable)',
    )).map((r) => r['name'] as String).toSet();
    final mergedForUpdate = <String, Object?>{};
    for (final entry in merged.entries) {
      if (tableCols.contains(entry.key)) {
        mergedForUpdate[entry.key] = entry.value;
      }
    }
    mergedForUpdate['modified'] = fresh['modified'];
    mergedForUpdate['mobile_uuid'] = row.mobileUuid;

    // Slim outbox no longer carries `retry_count` or `payload`; the
    // retry counter lives on docs__.sync_attempts (already incremented
    // in `_dispatchOnce`) and the merge base lives on
    // docs__.push_base_payload.
    //
    // Write `in_flight` directly (PR#36 round-2 M2) — NOT `pending`.
    // We recurse into `_process` below, which immediately calls
    // `markInFlight`, but the gap between this txn's commit and that
    // `markInFlight` is observable: a concurrent `runOnce` could see
    // `state='pending'` via `findByState(pending)` and double-dispatch
    // the same row. Going straight to `in_flight` closes the window;
    // the recursive `markInFlight` becomes an idempotent no-op.
    final outboxUpdate = <String, Object?>{
      'state': OutboxState.inFlight.wireName,
    };

    // Route both writes through the per-doctype WriteQueue when wired so
    // they share a transaction with concurrent writeback activity. Falls
    // back to a single `db.transaction` when no resolver is provided —
    // never two bare `db.update` calls: a crash between them would leave
    // docs__ merged but the outbox row still `in_flight`, which would
    // mis-assemble the payload on the next drain.
    if (writeQueueResolver != null) {
      final wq = _writeQueues.putIfAbsent(
        row.doctype,
        () => writeQueueResolver!(row.doctype),
      );
      await wq.submit<void>((txn) async {
        await txn.update(
          parentTable,
          mergedForUpdate,
          where: 'mobile_uuid = ?',
          whereArgs: [row.mobileUuid],
        );
        await txn.update(
          'outbox',
          outboxUpdate,
          where: 'id = ?',
          whereArgs: [row.id],
        );
      });
    } else {
      await db.transaction((txn) async {
        await txn.update(
          parentTable,
          mergedForUpdate,
          where: 'mobile_uuid = ?',
          whereArgs: [row.mobileUuid],
        );
        await txn.update(
          'outbox',
          outboxUpdate,
          where: 'id = ?',
          whereArgs: [row.id],
        );
      });
    }

    final updated = await outboxDao.findById(row.id);
    if (updated != null) {
      await _process(updated, mergeAttempted: true);
    }
  }

  String _methodFor(OutboxOperation op) {
    switch (op) {
      case OutboxOperation.insert:
        return 'POST';
      case OutboxOperation.update:
        return 'PUT';
      case OutboxOperation.submit:
        return 'SUBMIT';
      case OutboxOperation.cancel:
        return 'CANCEL';
      case OutboxOperation.delete:
        return 'DELETE';
    }
  }

  Future<Map<String, ChildInfo>> _childMetasFor(DocTypeMeta meta) async {
    final map = <String, ChildInfo>{};
    for (final f in meta.fields) {
      if (f.fieldtype == 'Table' || f.fieldtype == 'Table MultiSelect') {
        if (f.options == null || f.fieldname == null) continue;
        final childMeta = await childMetaResolver(f.options!);
        map[f.fieldname!] = ChildTableInfo(f.options!, childMeta);
      }
    }
    return map;
  }

  /// Default heuristic: any UUID-shaped string in the outbox payload is
  /// treated as a potential mobile_uuid dependency. The TierComputer
  /// further filters this against the actual pending set, so over-matching
  /// is harmless.
  static List<String> _defaultDependencyScanner(OutboxRow row) {
    if (row.payload == null || row.payload!.isEmpty) return const [];
    final uuidRe = RegExp(
      r'\b[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\b',
      caseSensitive: false,
    );
    return uuidRe
        .allMatches(row.payload!)
        .map((m) => m.group(0)!)
        .where((u) => u != row.mobileUuid)
        .toList();
  }

  /// Reads the row's `docs__<doctype>` mirror (and child rows) and returns
  /// every `<field>__is_local=1` value — these are mobile_uuids of
  /// upstream targets that must land before this row can be pushed. Used
  /// by [runOnce] to drive [TierComputer] so a parent INSERT lands in an
  /// earlier tier than its dependents instead of racing in tier 0.
  ///
  /// Failures (missing table, meta resolve error) return an empty list —
  /// the row falls through to whatever the default [dependencyScanner]
  /// returns. Worst case the row gets an extra retry as `blocked` rather
  /// than crashing the drain.
  Future<List<String>> _scanLocalDepsFor(OutboxRow row) async {
    final tableName = normalizeDoctypeTableName(row.doctype);
    if (!await sqliteTableExists(db, tableName)) return const [];
    final List<Map<String, Object?>> parentRows;
    try {
      parentRows = await db.query(
        tableName,
        where: 'mobile_uuid = ?',
        whereArgs: [row.mobileUuid],
        limit: 1,
      );
    } on DatabaseException {
      return const [];
    }
    if (parentRows.isEmpty) return const [];
    final parentData = parentRows.first;

    final DocTypeMeta meta;
    try {
      meta = await metaResolver(row.doctype);
    } catch (e, st) {
      debugPrint('PushEngine: metaResolver(${row.doctype}) failed — $e\n$st');
      return const [];
    }

    final deps = <String>{};
    _collectLocalLinkValues(parentData, meta, deps);

    for (final f in meta.fields) {
      if (f.fieldtype != 'Table' && f.fieldtype != 'Table MultiSelect') {
        continue;
      }
      final childDoctype = f.options;
      if (childDoctype == null || childDoctype.isEmpty) continue;
      final childTable = normalizeDoctypeTableName(childDoctype);
      if (!await sqliteTableExists(db, childTable)) continue;
      final List<Map<String, Object?>> childRows;
      try {
        childRows = await db.query(
          childTable,
          where: 'parent_uuid = ?',
          whereArgs: [row.mobileUuid],
        );
      } on DatabaseException {
        continue;
      }
      if (childRows.isEmpty) continue;
      final DocTypeMeta childMeta;
      try {
        childMeta = await childMetaResolver(childDoctype);
      } catch (e, st) {
        debugPrint(
          'PushEngine: childMetaResolver($childDoctype) failed — $e\n$st',
        );
        continue;
      }
      for (final cr in childRows) {
        _collectLocalLinkValues(cr, childMeta, deps);
      }
    }

    deps.remove(row.mobileUuid);
    return deps.toList();
  }

  static void _collectLocalLinkValues(
    Map<String, Object?> row,
    DocTypeMeta meta,
    Set<String> out,
  ) {
    for (final f in meta.fields) {
      final name = f.fieldname;
      if (name == null) continue;
      if (f.fieldtype != 'Link' && f.fieldtype != 'Dynamic Link') continue;
      if ((row['${name}__is_local'] as int?) != 1) continue;
      final v = row[name]?.toString();
      if (v == null || v.isEmpty) continue;
      out.add(v);
    }
  }
}

/// What one dispatch produced: the server's [response], and — when that
/// response is a server row ADOPTED rather than the reply to this POST — the
/// local payload it was adopted over, so the caller can tell whether the
/// server row already holds the local values.
class _Dispatched {
  final Map<String, dynamic> response;
  final Map<String, Object?>? adoptedOver;
  const _Dispatched(this.response, {this.adoptedOver});
}

/// Keys that are not record content: identity, bookkeeping and ordering.
const _adoptCompareSkip = <String>{
  'doctype',
  'name',
  'mobile_uuid',
  'modified',
  'creation',
  'owner',
  'modified_by',
  'docstatus',
  'idx',
  'parent',
  'parentfield',
  'parenttype',
};

/// Fieldtypes whose values compare by number. Everything else compares as
/// text, so "012" → "12" in a Data field is an edit (SPEC-0030 v1.6).
const _numericFieldtypes = <String>{
  'Int',
  'Float',
  'Currency',
  'Percent',
  'Check',
};

/// The numeric fieldnames of [meta], for [adoptedDiffersFromLocal].
Set<String> numericFieldnamesOf(DocTypeMeta meta) => {
  for (final f in meta.fields)
    if (f.fieldname != null && _numericFieldtypes.contains(f.fieldtype))
      f.fieldname!,
};

/// Whether the adopted server doc [server] differs from the local [payload]
/// (as `PayloadAssembler` built it, so system and local-only columns are
/// already excluded exactly as the push excludes them). SPEC-0030 v1.4.
///
/// Only keys present in both are compared: a key the server doc lacks cannot
/// be judged. Child tables compare row by row, in order, using
/// [childNumericFields] for the table's fieldname. Null and empty are equal.
/// A field in [numericFields] (Int/Float/Currency/Percent/Check per the
/// doctype meta) compares by value, so `1` and `"1"` match and booleans read
/// as 0/1. Every other field compares as text (v1.6): parsing text as numbers
/// judged "012" and "12" equal and lost the edit. Erring towards "differs"
/// costs one extra PUT; erring the other way loses an edit.
@visibleForTesting
bool adoptedDiffersFromLocal(
  Map<String, Object?> payload,
  Map<String, dynamic> server, {
  Set<String> numericFields = const {},
  Map<String, Set<String>> childNumericFields = const {},
}) {
  for (final entry in payload.entries) {
    final key = entry.key;
    if (_adoptCompareSkip.contains(key)) continue;
    if (!server.containsKey(key)) continue;
    final local = entry.value;
    final remote = server[key];
    if (local is List) {
      if (remote is! List || remote.length != local.length) return true;
      final childNumeric = childNumericFields[key] ?? const <String>{};
      for (var i = 0; i < local.length; i++) {
        final l = local[i];
        final r = remote[i];
        if (l is Map && r is Map) {
          if (adoptedDiffersFromLocal(
            Map<String, Object?>.from(l),
            Map<String, dynamic>.from(r),
            numericFields: childNumeric,
          )) {
            return true;
          }
        } else if (!_sameScalar(l, r, numeric: false)) {
          return true;
        }
      }
      continue;
    }
    if (!_sameScalar(local, remote, numeric: numericFields.contains(key))) {
      return true;
    }
  }
  return false;
}

bool _sameScalar(Object? a, Object? b, {required bool numeric}) {
  Object? norm(Object? v) {
    // v1.7: Frappe stores number and Check columns NOT NULL DEFAULT 0, so an
    // empty one and 0 are the same server value (QA r2: a cleared Check sent
    // null over 0 and cost a PUT).
    if (v == null) return numeric ? 0 : null;
    if (v is String && v.isEmpty) return numeric ? 0 : null;
    if (numeric && v is bool) return v ? 1 : 0;
    return v;
  }

  final x = norm(a);
  final y = norm(b);
  if (x == null || y == null) return x == y;
  if (numeric) {
    final nx = x is num ? x : num.tryParse(x.toString());
    final ny = y is num ? y : num.tryParse(y.toString());
    if (nx != null && ny != null) return nx == ny;
  }
  return x.toString() == y.toString();
}
