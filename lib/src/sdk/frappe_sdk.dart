// Copyright (c) 2026, Bhushan Barbuddhe and contributors
// For license information, please see license.txt

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../api/client.dart';
import '../api/exceptions.dart';
import '../concurrency/concurrency_pool.dart';
import '../concurrency/connectivity_watcher.dart';
import '../database/app_database.dart';
import '../database/daos/doctype_meta_dao.dart';
import '../database/daos/sdk_meta_dao.dart';
import '../models/doc_type_meta.dart';
import '../models/offline_mode.dart';
import '../models/offline_mode_notifier.dart';
import '../models/session_user.dart';
import '../query/unified_resolver.dart';
import '../services/auth_service.dart';
import '../services/local_writer.dart';
import '../services/meta_service.dart';
import '../services/permission_service.dart';
import '../services/session_user_service.dart';
import '../services/sync_controller.dart';
import '../services/sync_engine_builder.dart';
import '../services/sync_service.dart';
import '../services/offline_repository.dart';
import '../services/offline_transition_service.dart';
import '../services/link_option_service.dart';
import '../services/translation_service.dart';
import '../sync/pull_engine.dart';
import '../sync/push_engine.dart';
import '../sync/sync_state.dart';
import '../sync/sync_state_notifier.dart';

/// Main SDK initialization class for easy setup
class FrappeSDK {
  /// Whether the server rejects a repeated INSERT itself (an L2
  /// `before_insert` dedup hook). It does not: this was `true`, on the belief
  /// that mobile_control installs such a hook, which skipped the L3
  /// GET-by-mobile_uuid before every repeat POST. A POST that committed after
  /// the 30 s client timeout was then sent again, which put 767 duplicate
  /// Scheme Applications on prod (SPEC-0030 E1-D1). With `false`, every
  /// doctype carrying a `mobile_uuid` field gets the pre-retry check; an
  /// `autoname=field:mobile_uuid` doctype still picks L1.
  @visibleForTesting
  static const bool serverHasDedupHook = false;

  final String baseUrl;
  final String? databaseAppName;

  FrappeClient? _client;
  AppDatabase? _database;
  AuthService? _authService;
  MetaService? _metaService;
  PermissionService? _permissionService;
  TranslationService? _translationService;
  SyncService? _syncService;
  OfflineRepository? _repository;
  OfflineTransitionService? _offlineTransitionService;
  LinkOptionService? _linkOptionService;
  UnifiedResolver? _resolver;
  SessionUserService? _sessionUserService;

  // Push/pull engines + controller wired by [SyncEngineBuilder]. They
  // share `_syncStateNotifier` so the single observable surface for sync
  // activity flows through one notifier. The pools and notifier are kept
  // here so future consumers (e.g. a `sdk.syncState` stream getter or
  // runtime resize) can access them; the analyzer's unused-field warning
  // is suppressed until those public getters land.
  // ignore: unused_field
  ConcurrencyPool? _pushPool;
  // ignore: unused_field
  ConcurrencyPool? _pullPool;
  PushEngine? _pushEngine;
  // ignore: unused_field
  PullEngine? _pullEngine;
  Future<bool> Function()? _isOnlineOverrideForTesting;
  SyncController? _syncController;
  SyncStateNotifier? _syncStateNotifier;

  /// Live sync-state notifier. Non-null after [initialize] completes.
  /// Wire into [SyncStatusBar] to surface pull/push activity in the UI.
  SyncStateNotifier? get syncStateNotifier => _syncStateNotifier;

  /// Completes when the deferred boot-time meta + data sync settles.
  /// Null until [initialize] fires it for a restored (returning-user)
  /// session. The future never throws — failures surface via
  /// [syncStateNotifier]. Exposed for observability + tests so callers
  /// can await the initial sync without re-blocking `initialize()`.
  Future<void>? get initialSyncFuture => _initialSyncFuture;

  bool _initialized = false;

  /// One-shot lock for [initialize]. Set to a non-null Completer for the
  /// duration of an in-flight `initialize()` call so concurrent callers
  /// await the same future instead of racing through the body and each
  /// constructing parallel sets of services. Cleared when the body
  /// finishes (success or failure); on failure callers can retry.
  Completer<void>? _initInFlight;

  /// Set when [OfflineTransitionService.runDrainAndWipe] is fired
  /// in the background from [initialize] / [login]. [_runUpgradeClosurePull]
  /// awaits this before doing any per-doctype-table writes so a concurrent
  /// `wipeOfflineDocumentTables()` cannot drop a table mid-pull. Cleared
  /// once the drain settles.
  Future<void>? _pendingDrain;

  /// Tracks the fire-and-forget initial meta + data sync kicked off from
  /// [_doInitialize] for a restored session. Held so [initialSyncFuture]
  /// can expose it for observability + tests. Non-null only after a
  /// returning-user cold start that successfully restored a session.
  Future<void>? _initialSyncFuture;

  /// Cached synchronous online state — seeded from
  /// [ConnectivityWatcher.production] at init and kept fresh by the
  /// connectivity subscription so mid-session network flips reach the
  /// resolver without a manual probe. Conservative default (false) means
  /// the resolver starts in offline-only mode and switches to
  /// background-refresh mode once the first connectivity check resolves.
  bool _cachedOnline = false;

  /// Watcher + subscription that keep [_cachedOnline] in sync with the
  /// platform connectivity stream. Both are set up in [initialize] and
  /// torn down in [dispose].
  ConnectivityWatcher? _connectivityWatcher;
  StreamSubscription<bool>? _connectivitySub;

  /// Install-stable `mobile_uuid` read once from secure storage at init
  /// and reused by every push / link-option lambda. Avoids the secure-
  /// storage round-trip per outbox dispatch.
  String? _mobileUuid;

  /// Shared mutable holder for [OfflineMode]. Constructed once per session
  /// in [initialize] / [forTesting] and threaded into [OfflineRepository],
  /// [SyncService], and [UnifiedResolver]. A mid-session flip via
  /// [_applyOfflineFlag] is visible to every service through the notifier.
  OfflineModeNotifier? _modeNotifier;

  /// Fires (with `null`) after each batch pull operation completes —
  /// [_runUpgradeClosurePull] and [forcePullAll]. Home screen subscribes to
  /// this to refresh its document counts without polling.
  StreamController<void>? _syncCompleteController;

  /// Subscribe to receive a `void` event each time a batch pull finishes.
  /// The stream is broadcast so multiple listeners are safe.
  Stream<void>? get syncComplete$ => _syncCompleteController?.stream;

  /// Session-bound offline mode. Reads through [_modeNotifier] so mid-session
  /// flips by [_applyOfflineFlag] take effect immediately.
  OfflineMode get _offlineMode =>
      _modeNotifier?.value ??
      const OfflineMode(enabled: true, isPersisted: true);

  @visibleForTesting
  OfflineMode get offlineModeForTesting => _offlineMode;

  /// Test seam: directly mutate the shared notifier without going through
  /// [_applyOfflineFlag] (no persist, no transition dispatch).
  @visibleForTesting
  void flipOfflineModeForTesting(OfflineMode next) {
    _modeNotifier?.value = next;
  }

  FrappeSDK({
    required this.baseUrl,
    this.databaseAppName,
    this.isOnlineOverride,
  });

  /// Optional override for the SDK's connectivity probe (see
  /// [SyncService.isOnline]). When set, the platform's
  /// `connectivity_plus` check is replaced — the override decides whether
  /// `pullSync`/`pullSyncMany`/`pushSync` see the device as online.
  ///
  /// Production wiring should leave this null. The legitimate dev use is
  /// the emulator+`adb reverse` workflow, where the platform classifies
  /// the network as `none` despite HTTP working fine. Setting
  /// `isOnlineOverride: () async => true` in dev keeps sync running.
  ///
  /// If the override throws, [SyncService.isOnline] falls back to the
  /// platform probe.
  final Future<bool> Function()? isOnlineOverride;

  /// Test-only constructor: accepts a pre-built [AppDatabase] (e.g. in-memory).
  /// Wires all services directly without calling [initialize()].
  /// Avoids FlutterSecureStorage (not available in unit/widget tests).
  ///
  /// Defaults to offline-mode (`enabled: true, isPersisted: true`) so
  /// existing tests that don't pass [offlineMode] keep their previous
  /// behaviour. Tests exercising the online-mode passthroughs should
  /// pass `offlineMode: const OfflineMode(enabled: false, isPersisted: true)`.
  @visibleForTesting
  FrappeSDK.forTesting(
    this.baseUrl,
    AppDatabase database, {
    OfflineMode offlineMode = const OfflineMode(
      enabled: true,
      isPersisted: true,
    ),
  }) : databaseAppName = null,
       isOnlineOverride = null {
    _database = database;
    _modeNotifier = OfflineModeNotifier(offlineMode);
    _syncCompleteController = StreamController<void>.broadcast();
    // Create FrappeClient directly — avoids AuthService.initialize() which
    // writes to FlutterSecureStorage and is unavailable in widget tests.
    _client = FrappeClient(baseUrl);
    // Use AuthService.forTesting so the client and database are wired up
    // without touching FlutterSecureStorage. This means sdk.auth methods
    // (e.g. getOrCreateMobileUuid, restoreSession) won't throw "not
    // initialized" if called from any production code path under test.
    _authService = AuthService.forTesting(_client!, database: database);
    _metaService = MetaService(_client!, _database!);
    final testMetaService = _metaService!;
    final testMetaFn = testMetaService.getMeta;
    final testLocalWriter = LocalWriter(database.rawDatabase, testMetaFn);
    _repository = OfflineRepository(
      _database!,
      localWriter: testLocalWriter,
      offlineModeNotifier: _modeNotifier!,
      client: _client,
      metaFetcher: testMetaFn,
    );
    _permissionService = PermissionService(_client!, _database!);
    _translationService = TranslationService(_client!);
    _syncService = SyncService(
      _client!,
      _repository!,
      _database!,
      getMobileUuid: () async => 'test-uuid',
      offlineModeNotifier: _modeNotifier!,
    );
    final testResolver = UnifiedResolver(
      db: database.rawDatabase,
      metaDao: DoctypeMetaDao(database.rawDatabase),
      isOnline: () => false,
      backgroundFetch: (_, _) async {},
      metaResolver: testMetaFn,
      offlineModeNotifier: _modeNotifier!,
      client: _client,
    );
    _resolver = testResolver;
    _linkOptionService = LinkOptionService(
      testResolver,
      testMetaFn,
      syncComplete$: _syncCompleteController?.stream,
    );
    _offlineTransitionService = OfflineTransitionService(
      database: _database!,
      drainSyncFactory: () async => SyncService(
        _client!,
        _repository!,
        _database!,
        getMobileUuid: () async => 'test-uuid',
        offlineMode: const OfflineMode(enabled: true, isPersisted: true),
      ),
      residueCounter: _residueCount,
    );
    _sessionUserService = SessionUserService(_database!.rawDatabase);
    _initialized = true;
  }

  /// Initialize SDK (call this first).
  ///
  /// [autoRestoreAndSync] (optional, default `false`):
  /// - tries to restore session (mobile_auth / OAuth / API key)
  /// - if successful, runs an initial metadata + data sync for mobile doctypes
  Future<void> initialize([bool autoRestoreAndSync = false]) async {
    if (_initialized) return;
    final inFlight = _initInFlight;
    if (inFlight != null) return inFlight.future;
    final completer = Completer<void>();
    _initInFlight = completer;
    try {
      await _doInitialize(autoRestoreAndSync);
      completer.complete();
    } catch (e, st) {
      // _doInitialize creates `_syncCompleteController` mid-flight and
      // may throw after that line. `dispose()` only runs against a
      // fully-initialized SDK, so without this cleanup the orphan
      // StreamController leaks (subscribers never see done, GC can't
      // reach it). PR#36 round-2 M9.
      final ctrl = _syncCompleteController;
      if (ctrl != null && !ctrl.isClosed) {
        await ctrl.close();
      }
      _syncCompleteController = null;
      completer.completeError(e, st);
      rethrow;
    } finally {
      _initInFlight = null;
    }
  }

  Future<void> _doInitialize(bool autoRestoreAndSync) async {
    _database = await AppDatabase.getInstance(appName: databaseAppName);
    _authService = AuthService();
    _authService!.initialize(baseUrl, database: _database);

    // Use the same authenticated client instance everywhere so that
    // meta/sync/link-options calls always carry the Bearer token / API key.
    _client = _authService!.client;

    // Read the install-stable mobile_uuid ONCE up front so the per-push
    // and per-link-options lambdas below can return it without hitting
    // secure storage again on every dispatch (L1).
    _mobileUuid = await _authService!.getOrCreateMobileUuid();

    // Resolve session-bound offline mode BEFORE constructing services so
    // every service receives the correct mode through its constructor.
    final persistedMode = await SdkMetaDao(
      _database!.rawDatabase,
    ).readOfflineMode();
    final resolvedMode = await _resolveBootMode(persistedMode);
    _modeNotifier = OfflineModeNotifier(resolvedMode);
    _syncCompleteController = StreamController<void>.broadcast();

    _metaService = MetaService(_client!, _database!);
    final rawDb = _database!.rawDatabase;
    final metaSvc = _metaService!;
    final metaFn = metaSvc.getMeta;
    final localWriter = LocalWriter(rawDb, metaFn);
    _repository = OfflineRepository(
      _database!,
      localWriter: localWriter,
      offlineModeNotifier: _modeNotifier!,
      client: _client!,
      metaFetcher: metaFn,
    );
    _permissionService = PermissionService(_client!, _database!);
    _translationService = TranslationService(_client!);
    // Build the sync engine pack (PushEngine + PullEngine + SyncController +
    // shared SyncStateNotifier + two ConcurrencyPools). PushEngine becomes
    // the production push driver. SyncService below holds a closure that
    // delegates pushSync() to PushEngine.runOnce().
    final pack = await SyncEngineBuilder.build(
      database: _database!,
      client: _client!,
      metaResolver: metaFn,
      runPullFn: _runPullForController,
      applyServerDoc: (doctype, doc) async {
        final serverName = doc['name'] as String? ?? '';
        await _repository!.applyServerDocument(
          doctype: doctype,
          serverName: serverName,
          data: doc,
        );
      },
      runPullForDoctypes: _runPullForDoctypesViaController,
      // See [serverHasDedupHook]: no server dedup hook exists, so the
      // engine runs the L3 GET-by-mobile_uuid before any repeat INSERT.
      serverHasDedupHook: serverHasDedupHook,
      // Scopes that GET to the signed-in user's own records.
      currentUser: () => _authService?.currentUserInfo?.email,
      // Closes the SDK meta-cache race: PullEngine reconciles the
      // on-disk schema against the meta it's about to apply, just before
      // each doctype's pull loop runs.
      schemaReconciler: _repository!.reconcileParentTableForMeta,
    );
    _syncStateNotifier = pack.notifier;
    _pushPool = pack.pushPool;
    _pullPool = pack.pullPool;
    _pushEngine = pack.pushEngine;
    _pullEngine = pack.pullEngine;
    _syncController = pack.controller;

    // Surface MetaService.checkAndSyncDoctypes failures on the observable
    // SyncState instead of stranding them in `debugPrint` — UI can now
    // expose a "meta failures: N" indicator and list affected doctypes.
    _metaService!.onMetaSyncFailure = (doctype, error) {
      _syncStateNotifier?.recordMetaSyncFailure(doctype, error.toString());
    };
    _metaService!.onMetaSyncRecovered = (doctype) {
      _syncStateNotifier?.clearMetaSyncFailure(doctype);
    };

    _syncService = SyncService(
      _client!,
      _repository!,
      _database!,
      getMobileUuid: _resolveMobileUuid,
      offlineModeNotifier: _modeNotifier!,
      pushRunner: () => _pushEngine!.runOnce(),
      isOnlineOverride: isOnlineOverride,
    );
    // Build UnifiedResolver — single read path for all offline queries.
    // Probe connectivity once here AND subscribe to the platform
    // connectivity stream so mid-session network flips refresh
    // `_cachedOnline` immediately. Downstream callers (resolver,
    // `_initialMetaAndDataSync`) read `_cachedOnline` instead of probing
    // again, keeping the hot path to a single field read.
    final watcher = await ConnectivityWatcher.production();
    _connectivityWatcher = watcher;
    _cachedOnline = watcher.isOnline;
    _connectivitySub = watcher.onChange.listen((online) {
      _cachedOnline = online;
    });
    final syncSvc = _syncService!;
    final resolver = UnifiedResolver(
      db: rawDb,
      metaDao: DoctypeMetaDao(rawDb),
      isOnline: () => _cachedOnline,
      backgroundFetch: (doctype, _) async {
        // Use the waiting variant — when the closure-pull batch holds
        // the SyncMutex, we want this call to queue behind it instead
        // of returning "Sync already in progress" silently. The picker
        // that triggered us is showing empty until data lands, so
        // dropping the request is the worse outcome.
        try {
          await syncSvc.pullSyncWaiting(doctype: doctype);
        } catch (e, st) {
          // ignore: avoid_print
          print('FrappeSDK: background pullSync($doctype) failed — $e\n$st');
        }
      },
      metaResolver: metaFn,
      offlineModeNotifier: _modeNotifier!,
      client: _client!,
    );
    _resolver = resolver;
    _linkOptionService = LinkOptionService(
      resolver,
      metaFn,
      syncComplete$: _syncCompleteController?.stream,
    );

    // Build the offline-transition service. It owns its own broadcast
    // stream; consumers subscribe via `sdk.offlineTransition.stream`.
    // The drain factory builds a one-shot SyncService with offline mode
    // forced on so its public methods actually run, regardless of the
    // session-bound mode (which is `false` when the transition fires).
    _offlineTransitionService = OfflineTransitionService(
      database: _database!,
      drainSyncFactory: () async => SyncService(
        _client!,
        _repository!,
        _database!,
        getMobileUuid: _resolveMobileUuid,
        offlineMode: const OfflineMode(enabled: true, isPersisted: true),
        // The drain SyncService delegates to the same PushEngine instance
        // the SDK owns; the drain runs PushEngine.runOnce() to drain the
        // outbox before the local-state wipe.
        pushRunner: () => _pushEngine!.runOnce(),
      ),
      residueCounter: _residueCount,
    );

    _sessionUserService = SessionUserService(_database!.rawDatabase);
    // Best-effort: re-hydrate any persisted SessionUser from the previous
    // app run. Idempotent — no-op when sdk_meta.session_user_json is null.
    await _sessionUserService!.restoreFromDb();

    _initialized = true;

    if (autoRestoreAndSync) {
      final restored = await _authService!.restoreSession();
      if (restored) {
        // Kick off the offline → online transition in the background
        // (do NOT await). Reasoning: initialize() runs before runApp()
        // mounts any widgets. Awaiting would deadlock on
        // [TransitionDrainFailed] because no UI exists to call
        // retry()/forceExit() — see Spec §10.4(b). Letting it run
        // concurrently lets the consumer mount [OfflineTransitionGuard]
        // and drive the flow once the widget tree is up.
        if (persistedMode.isPersisted &&
            !persistedMode.enabled &&
            await _hasResidualOfflineState()) {
          // Track the drain future so [_runUpgradeClosurePull] can await
          // it before writing to per-doctype tables — preventing a wipe
          // from racing with a closure pull mid-write. Cannot await here
          // because [TransitionDrainFailed] parks waiting for retry() /
          // forceExit() from the UI, which isn't mounted yet.
          _pendingDrain = _offlineTransitionService!
              .runDrainAndWipe()
              .whenComplete(() => _pendingDrain = null);
          unawaited(_pendingDrain!);
        }
        // Deferred intentionally — do NOT await. `initialize()` runs
        // BEFORE the host's `runApp()` mounts any widgets, so awaiting
        // the full initial meta + data sync here (permissions refresh,
        // meta reconcile, config resync, and the offline closure pull —
        // tens of seconds for a returning user) blocks the first frame
        // and leaves a blank white screen until the sync settles. Firing
        // it unawaited lets `initialize()` return immediately so the UI
        // mounts right away; the sync then streams progress via
        // [syncStateNotifier] (`isInitialSync` drives a non-blocking
        // "Syncing…" banner over live content instead of a splash).
        //
        // Safe to defer: nothing after this line in [_doInitialize]
        // depends on the sync having completed (the method ends here),
        // and `restoreSession()` above already ran awaited so
        // `isAuthenticated` is set — the host can route to the authed
        // shell without waiting. The splash-hang concern (wrong /
        // unresponsive server) remains handled inside
        // [_initialMetaAndDataSync] by a short-timeout permissions probe.
        // Tracked in [_initialSyncFuture] / [initialSyncFuture] for
        // observability + tests.
        _initialSyncFuture = _initialMetaAndDataSync().catchError(
          (Object e, StackTrace st) {
            // Deferred + unawaited: nothing downstream awaits this future,
            // so any error it throws (a closure-pull failure, or the
            // sync-complete controller being closed mid-boot during
            // dispose) would otherwise surface as an UNHANDLED async
            // exception now that we no longer await it. Swallow + log —
            // the UI is already mounted and the surveyor can re-trigger
            // via the Home sync pill.
            debugPrint('FrappeSDK: deferred initial sync failed — $e\n$st');
          },
        );
        unawaited(_initialSyncFuture!);
      }
    }
  }

  /// Runs the offline → online transition if the trigger condition is
  /// satisfied (persisted flag is `false`, residue exists). Idempotent
  /// when no transition is needed.
  ///
  /// Use from inside a widget that has the SDK reference, after the UI
  /// is mounted. [OfflineTransitionGuard] wraps this for convenience.
  Future<void> runOfflineTransitionIfPending() async {
    if (!_initialized) return;
    final persisted = await SdkMetaDao(
      _database!.rawDatabase,
    ).readOfflineMode();
    if (persisted.isPersisted &&
        !persisted.enabled &&
        await _hasResidualOfflineState()) {
      await _offlineTransitionService!.runDrainAndWipe();
    }
  }

  /// Re-run the boot-time metadata + data sync. Host apps wire this to a
  /// "Retry" action on the UI banner they show when
  /// [syncStateNotifier]'s `lastError` populates with `code == 'network'`
  /// — the only sanctioned way to retry a failed initial sync without
  /// going through full logout/login.
  ///
  /// Returns the future that completes when the boot sync settles (or
  /// fails fast on the short-timeout probe). The future never throws —
  /// failures are reported via [syncStateNotifier].
  Future<void> retryInitialMetaAndDataSync() async {
    if (!_initialized) return;
    await _initialMetaAndDataSync();
  }

  /// Resolves the session-bound offline mode from the persisted record.
  ///
  /// - Persisted value present → use it verbatim. The
  ///   persisted=online + residue case is handled by the explicit
  ///   transition flow in [_runOfflineToOnlineTransitionIfNeeded] —
  ///   this method does not stay-offline as a guard (P3 replaced the
  ///   P2 guard with the real drain/wipe path).
  /// - Unpersisted + residue on disk → assume legacy offline install,
  ///   boot offline this session (the next login persists the real value).
  /// - Unpersisted + no residue → fresh install, boot online.
  Future<OfflineMode> _resolveBootMode(OfflineMode persisted) async {
    if (persisted.isPersisted) return persisted;
    final hasResidue = await _hasResidualOfflineState();
    return OfflineMode(enabled: hasResidue, isPersisted: false);
  }

  /// Counts pending records that need to be drained before the
  /// offline → online transition can wipe local state. Used by
  /// [OfflineTransitionService] for both the trigger check and the
  /// progress UI.
  Future<int> _residueCount() async {
    if (_database == null) return 0;
    final raw = _database!.rawDatabase;
    final outboxRows = await raw.rawQuery('SELECT COUNT(*) AS c FROM outbox');
    final attachRows = await raw.rawQuery(
      'SELECT COUNT(*) AS c FROM pending_attachments',
    );
    final outboxCount = (outboxRows.first['c'] as int?) ?? 0;
    final attachCount = (attachRows.first['c'] as int?) ?? 0;
    return outboxCount + attachCount;
  }

  /// Returns true iff any of the offline-only data structures contain
  /// state from a previous offline-mode session.
  Future<bool> _hasResidualOfflineState() async {
    if (_database == null) return false;
    final raw = _database!.rawDatabase;

    final tableRows = await raw.rawQuery(
      "SELECT name FROM sqlite_master "
      "WHERE type='table' AND name LIKE 'docs\\_\\_%' ESCAPE '\\' LIMIT 1",
    );
    if (tableRows.isNotEmpty) return true;

    final outboxRows = await raw.rawQuery('SELECT 1 FROM outbox LIMIT 1');
    if (outboxRows.isNotEmpty) return true;

    final attachRows = await raw.rawQuery(
      'SELECT 1 FROM pending_attachments LIMIT 1',
    );
    if (attachRows.isNotEmpty) return true;

    return false;
  }

  @visibleForTesting
  Future<bool> hasResidualOfflineStateForTesting() =>
      _hasResidualOfflineState();

  @visibleForTesting
  Future<OfflineMode> resolveBootModeForTesting(OfflineMode persisted) =>
      _resolveBootMode(persisted);

  /// Fires the deferred boot/login meta + data sync and TRACKS it in
  /// [_initialSyncFuture] (surfaced via [initialSyncFuture]) so a caller can
  /// `await (sdk.initialSyncFuture ?? sdk.runClosurePull())` and observe the
  /// login-fired pull instead of starting a SECOND concurrent one — a second
  /// pull under the sync mutex roughly doubles first-sync wall time.
  ///
  /// Uses the SAME `.catchError` swallow as the restored-session path in
  /// [_doInitialize]: the future is unawaited, so any error it throws (a
  /// closure-pull failure, or the sync-complete controller being closed
  /// mid-boot during dispose) would otherwise surface as an UNHANDLED async
  /// exception. The UI observes progress/failures via [syncStateNotifier].
  void _fireInitialSyncTracked() {
    _initialSyncFuture = _initialMetaAndDataSync().catchError(
      (Object e, StackTrace st) {
        debugPrint('FrappeSDK: login-fired initial sync failed — $e\n$st');
      },
    );
    unawaited(_initialSyncFuture!);
  }

  /// Login with username and password (stateless, returns user info)
  Future<Map<String, dynamic>> login(String username, String password) async {
    if (!_initialized) await initialize();
    // Capture the device's last-authenticated identity BEFORE _authService
    // overwrites the auth-token row with the incoming user — see
    // [_wipeIfUserSwitched] for why the previous identity must be read first.
    final previousUser = await _persistedDeviceUser();
    final response = await _authService!.login(username, password);
    await _wipeIfUserSwitched(previousUser, response);
    await _permissionService!.saveFromLoginResponse(response['permissions']);
    // New login = fresh permissions; drop any prior session's 403 skips
    // so the closure pull re-evaluates every doctype for this user.
    await _clearPermissionSkipSet();
    final lang = response['language'] as String?;
    if (lang != null && lang.isNotEmpty) {
      await _translationService?.setLocale(lang);
    }
    _setSessionUserFromLoginResponse(response);
    await _persistOfflineFlagFromLogin(response);
    // Always run meta + config sync after login, regardless of
    // offline_enabled. Online mode still needs accurate doctype meta for
    // form rendering, list view fields, and Link pickers. The closure pull
    // inside _initialMetaAndDataSync short-circuits when offline is false.
    // Tracked in [_initialSyncFuture] so the app bootstrap can await THIS
    // pull rather than starting a second concurrent one.
    _fireInitialSyncTracked();
    return response;
  }

  /// Send OTP to mobile number for login. Returns response (e.g. tmp_id).
  Future<Map<String, dynamic>> sendLoginOtp(String mobileNo) async {
    if (!_initialized) await initialize();
    return await _authService!.sendLoginOtp(mobileNo);
  }

  /// Verify OTP and complete login. Returns same shape as [login].
  Future<Map<String, dynamic>> verifyLoginOtp(String tmpId, String otp) async {
    if (!_initialized) await initialize();
    // Capture the device's last-authenticated identity BEFORE _authService
    // overwrites the auth-token row with the incoming user — see
    // [_wipeIfUserSwitched].
    final previousUser = await _persistedDeviceUser();
    final response = await _authService!.verifyLoginOtp(tmpId, otp);
    await _wipeIfUserSwitched(previousUser, response);
    await _permissionService!.saveFromLoginResponse(response['permissions']);
    // New login = fresh permissions; drop any prior session's 403 skips
    // so the closure pull re-evaluates every doctype for this user.
    await _clearPermissionSkipSet();
    final lang = response['language'] as String?;
    if (lang != null && lang.isNotEmpty) {
      await _translationService?.setLocale(lang);
    }
    _setSessionUserFromLoginResponse(response);
    await _persistOfflineFlagFromLogin(response);
    // See login() — full meta sync runs unconditionally so online mode
    // also gets fresh field definitions / configuration. Tracked in
    // [_initialSyncFuture] so the bootstrap awaits it (no double-pull).
    _fireInitialSyncTracked();
    return response;
  }

  /// Reads the device's last-authenticated user identity from persistent
  /// storage. Prefers the auth-token row (the credential the device last
  /// held); falls back to the persisted session user. MUST be called BEFORE
  /// [AuthService.login] / [AuthService.verifyLoginOtp], which overwrite the
  /// auth-token row with the incoming user. Best-effort — never throws.
  Future<String?> _persistedDeviceUser() async {
    final db = _database;
    if (db != null) {
      try {
        final token = await db.authTokenDao.getCurrentToken();
        final u = token?.user.trim();
        if (u != null && u.isNotEmpty) return u;
      } catch (e, st) {
        // ignore: avoid_print
        print('FrappeSDK: _persistedDeviceUser token read failed — $e\n$st');
      }
    }
    final sessionName = _sessionUserService?.current?.name.trim();
    if (sessionName != null && sessionName.isNotEmpty) return sessionName;
    return null;
  }

  /// True when a persisted [previous] identity exists AND differs from the
  /// [incoming] login identity (case-insensitive). A null/empty [previous]
  /// means a clean slate (fresh install, or a clean logout already wiped),
  /// so no wipe is needed. A null/empty [incoming] means we cannot tell who
  /// is logging in — we do NOT wipe, so a legitimate same-user session's
  /// offline drafts/outbox are never destroyed.
  bool _isDifferentUser(String? previous, String? incoming) {
    if (previous == null || previous.isEmpty) return false;
    if (incoming == null || incoming.isEmpty) return false;
    return previous.toLowerCase() != incoming.toLowerCase();
  }

  /// Data-isolation guard for shared devices (SWF-2026-64870). When the
  /// [response]'s user differs from the device's [previousUser] — a genuine
  /// account switch, or a prior UNCLEAN session end (token-refresh failure,
  /// crash, or swallowed logout) that never ran the logout wipe — drop the
  /// previous user's entire local SQLite mirror BEFORE persisting the new
  /// session or running any meta/data sync. This resets delta cursors so the
  /// initial sync does a clean FULL pull and the next user never inherits
  /// leftover rows / name.
  ///
  /// Same-user re-login is a no-op here, so offline drafts + the outbox
  /// survive a returning surveyor (offline-first contract).
  Future<void> _wipeIfUserSwitched(
    String? previousUser,
    Map<String, dynamic> response,
  ) async {
    final incomingUser = (response['user'] as String?)?.trim();
    if (!_isDifferentUser(previousUser, incomingUser)) return;

    // Queue behind any in-flight push/pull (e.g. a still-running boot sync
    // from the previous session) so clearAllData doesn't drop a table
    // mid-write — the same protection logout() uses.
    await _syncService!.protect(() async {
      await AppDatabase.clearAllData();
    });

    // clearAllData drops+recreates every table, including the auth-token row
    // and the mobile-form doctype-meta flags the just-completed login wrote.
    // Replay them onto the clean DB (no network) so restoreSession() works
    // on the next cold start and the closure pull has its mobile-form metas.
    await _authService!.reapplyLoginResponse(response);

    // In-memory mirrors of the now-dropped DB state (identical teardown to
    // logout()) so the closure pull doesn't short-circuit against a cache
    // that still remembers dropped tables.
    _repository?.invalidateMetaCache();
    _metaService?.clearCache();

    // A permission-skip earned by the previous user must not suppress the
    // new user's closure pull.
    await _clearPermissionSkipSet();
  }

  /// Login with API key
  Future<bool> loginWithApiKey(String apiKey, String apiSecret) async {
    if (!_initialized) await initialize();
    final ok = await _authService!.loginWithApiKey(apiKey, apiSecret);
    if (ok) await _fetchUserInfoAndApply();
    return ok;
  }

  /// Prepare OAuth login: returns authorize_url and code_verifier. Open URL in browser/WebView; capture redirect with ?code=... then call loginWithOAuth.
  Future<Map<String, String>> prepareOAuthLogin({
    required String clientId,
    required String redirectUri,
    String scope = 'openid all',
    String? state,
  }) async {
    if (!_initialized) await initialize();
    return AuthService.prepareOAuthLogin(
      baseUrl: baseUrl,
      clientId: clientId,
      redirectUri: redirectUri,
      scope: scope,
      state: state,
    );
  }

  /// Login via Frappe OAuth 2.0 (authorization code + PKCE). Call after user authorizes and you have the code from redirect.
  Future<bool> loginWithOAuth({
    required String code,
    required String codeVerifier,
    required String clientId,
    required String redirectUri,
  }) async {
    if (!_initialized) await initialize();
    final ok = await _authService!.loginWithOAuth(
      code: code,
      codeVerifier: codeVerifier,
      clientId: clientId,
      redirectUri: redirectUri,
    );
    if (ok) await _fetchUserInfoAndApply();
    return ok;
  }

  /// Logout and fully wipe local DB state. Set [clearDatabase] = false to
  /// keep every table untouched (e.g. when the caller drives its own teardown).
  ///
  /// **Full nuke:** drops every application-owned table — including
  /// `doctype_meta` and `sdk_meta` — and rebuilds the base schema from
  /// scratch via [AppDatabase.clearAllData]. The next login re-fetches all
  /// metas from the server, so a different user logging in starts from a
  /// truly clean slate (no leftover field JSON, no leftover cursors, no
  /// leftover offline-mode flag).
  ///
  /// Trade-off: post-logout login takes longer because every doctype meta
  /// must round-trip to the server again. The previous targeted wipe
  /// preserved `doctype_meta.metaJson` to avoid this — but that left
  /// stale rows around when users switched accounts on a shared device,
  /// which made debugging permission/closure issues painful.
  ///
  /// Per-doctype `docs__*` tables are recreated lazily on the next pull
  /// via [OfflineRepository.ensureSchemaForClosure].
  ///
  /// In-memory caches that mirror DB state are also cleared so a returning
  /// user (or different user) doesn't hit stale-cache bugs — e.g.
  /// `_ensurePerDoctypeTable` short-circuiting against a cache that still
  /// remembers a table that was just dropped.
  Future<void> logout({bool clearDatabase = true}) async {
    if (!_initialized) {
      throw StateError(
        'Cannot logout: SDK not initialized. Call initialize() first.',
      );
    }
    // Protect clearAllData() from racing an in-flight push or pull —
    // protect() queues this behind any held SyncMutex so no push writes hit
    // a table that gets dropped mid-write.
    await _syncService!.protect(() async {
      await _authService!.logout(clearDatabase: clearDatabase);
    });
    if (clearDatabase) {
      // In-memory mirrors of the now-dropped DB state. Without these, the
      // next session would short-circuit table-existence checks against a
      // cache that still remembers tables that no longer exist.
      _repository?.invalidateMetaCache();
      _metaService?.clearCache();
      _modeNotifier?.value = const OfflineMode(
        enabled: false,
        isPersisted: false,
      );
    }
    // The notifier outlives session boundaries; drop a stale boot-sync
    // banner so the next login doesn't inherit the previous session's
    // unreachable-server state.
    _syncStateNotifier?.clearLastError();

    // Permissions are per user/session — a permission-skip earned this
    // session must not suppress a pull for whoever logs in next.
    await _clearPermissionSkipSet();
  }

  /// Clears the persistent permission-skip set (closure-dependency
  /// doctypes that returned a hard 403 during a prior pull). Called on
  /// genuine login and on logout only — NOT on the every-boot permission
  /// refresh ([_initialMetaAndDataSync] → [PermissionService.syncFromApi]),
  /// so the skip set survives cold starts and keeps pruning the 403 storm.
  /// Best-effort: a failure here is logged, never thrown.
  Future<void> _clearPermissionSkipSet() async {
    final db = _database;
    if (db == null) return;
    try {
      await SdkMetaDao(db.rawDatabase).clearSkippedDoctypes();
    } catch (e, st) {
      // ignore: avoid_print
      print('FrappeSDK: clearPermissionSkipSet failed — $e\n$st');
    }
  }

  /// Get Frappe API client (for direct API calls)
  ///
  /// Example:
  /// ```dart
  /// final client = sdk.api;
  /// await client.document.createDocument('Customer', {'name': 'Test'});
  /// ```
  FrappeClient get api {
    if (!_initialized) {
      throw Exception('SDK not initialized. Call initialize() first.');
    }
    return _client!;
  }

  /// Get Auth Service
  AuthService get auth {
    if (!_initialized) {
      throw Exception('SDK not initialized. Call initialize() first.');
    }
    return _authService!;
  }

  /// Get Meta Service
  MetaService get meta {
    if (!_initialized) {
      throw Exception('SDK not initialized. Call initialize() first.');
    }
    return _metaService!;
  }

  /// Get Permission Service (doctype read/write/create/delete from login or mobile_auth.permissions)
  PermissionService get permissions {
    if (!_initialized) {
      throw Exception('SDK not initialized. Call initialize() first.');
    }
    return _permissionService!;
  }

  /// Get Translation Service (Frappe translations via mobile_auth.get_translations).
  /// Use [TranslationService.loadTranslations] then [TranslationService.translate] or [TranslationService.call].
  TranslationService get translations {
    if (!_initialized) {
      throw Exception('SDK not initialized. Call initialize() first.');
    }
    return _translationService!;
  }

  /// Get Sync Service
  SyncService get sync {
    if (!_initialized) {
      throw Exception('SDK not initialized. Call initialize() first.');
    }
    return _syncService!;
  }

  /// Get the SessionUser service. Spec §6.6.
  ///
  /// The consumer wires login response → [SessionUser] via this service:
  /// `FrappeSDK.instance.sessionUserService.set(SessionUser.fromJson(loginResponse))`
  /// after a successful auth call. Logout flows call `.clear()` before
  /// running [AtomicWipe.wipe] to drop the persisted JSON.
  SessionUserService get sessionUserService {
    if (!_initialized) {
      throw Exception('SDK not initialized. Call initialize() first.');
    }
    return _sessionUserService!;
  }

  /// Convenience: current logged-in user, or null if no session has
  /// been populated yet (e.g. fresh install before login).
  SessionUser? get sessionUser => _sessionUserService?.current;

  /// Convenience: stream of [SessionUser] changes — fires on `set()` and
  /// `clear()`. Restored state from disk does NOT fire (use the synchronous
  /// [sessionUser] getter for the initial read).
  Stream<SessionUser?>? get sessionUser$ => _sessionUserService?.stream;

  /// Get Repository (for offline operations)
  OfflineRepository get repository {
    if (!_initialized) {
      throw Exception('SDK not initialized. Call initialize() first.');
    }
    return _repository!;
  }

  /// Single canonical read path for list and count queries. Branches on
  /// the session-bound [OfflineMode] under the hood:
  /// - offline → per-doctype `docs__<doctype>` tables via FilterParser
  /// - online → `frappe.client.get_list` / `frappe.client.get_count`
  UnifiedResolver get resolver {
    if (!_initialized) {
      throw Exception('SDK not initialized. Call initialize() first.');
    }
    return _resolver!;
  }

  /// Get the offline → online transition service.
  ///
  /// Subscribers listen on [OfflineTransitionService.stream] to react
  /// to drain progress, drain failures, and the wipe step. Consumer
  /// apps mount [OfflineTransitionScreen] above their router driven by
  /// this stream. Spec §7.
  OfflineTransitionService get offlineTransition {
    if (!_initialized) {
      throw Exception('SDK not initialized. Call initialize() first.');
    }
    return _offlineTransitionService!;
  }

  /// Get Link Option Service
  LinkOptionService get linkOptions {
    if (!_initialized) {
      throw Exception('SDK not initialized. Call initialize() first.');
    }
    return _linkOptionService!;
  }

  /// Get Database instance
  AppDatabase get database {
    if (!_initialized) {
      throw Exception('SDK not initialized. Call initialize() first.');
    }
    return _database!;
  }

  /// Imperative sync surface backing the sync error UI: `pendingErrors`,
  /// `retry(outboxId)`, `retryAll`, `resolveConflict`. Returns `null`
  /// when the SDK was bootstrapped without an outbox-backed sync engine
  /// (e.g. some test seams) so call sites can render a static banner
  /// without retry affordances.
  SyncController? get syncController => _syncController;

  /// Check if authenticated
  bool get isAuthenticated => _authService?.isAuthenticated ?? false;

  /// Roles for the currently authenticated user (if provided by backend).
  List<String> get roles => _authService?.roles ?? const [];

  /// Returns the current authenticated user's info, or null.
  ({String email, String fullName})? get currentUser =>
      _authService?.currentUserInfo;

  /// Stable UUID for this device/install. Use when creating docs from
  /// mobile so server can set mobile_uuid. Memoised — secure storage is
  /// read at most once per SDK instance (initial read happens during
  /// [_doInitialize]).
  Future<String> getMobileUuid() async {
    if (!_initialized) await initialize();
    return _resolveMobileUuid();
  }

  /// Internal helper used by every per-push / per-link-options lambda.
  /// Returns the cached uuid synchronously when available, falling back
  /// to a live secure-storage read if init hasn't populated the cache yet
  /// (e.g. in test seams that bypass [_doInitialize]).
  Future<String> _resolveMobileUuid() async {
    final cached = _mobileUuid;
    if (cached != null && cached.isNotEmpty) return cached;
    final fresh = await _authService!.getOrCreateMobileUuid();
    _mobileUuid = fresh;
    return fresh;
  }

  /// Prefetch metadata for mobile form doctypes into DB only (no in-memory cache).
  /// Use this at app start; meta is loaded into cache only when getMeta(doctype) is used.
  Future<void> loadMetadata() async {
    if (!_initialized) await initialize();
    await _metaService!.prefetchMobileFormDoctypes();
  }

  /// Sync all mobile form doctypes
  Future<void> syncAll() async {
    if (!_initialized) await initialize();
    await _metaService!.syncAllMobileFormDoctypes();
  }

  /// Check and sync doctypes from login response on app launch.
  ///
  /// Compares timestamps from mobile_form_names with stored doctype meta
  /// and syncs any that have been updated or are new.
  Future<void> checkAndSyncDoctypes() async {
    if (!_initialized) await initialize();
    await _metaService!.checkAndSyncDoctypes();
  }

  /// Resync mobile configuration from server.
  ///
  /// Calls `mobile_auth.configuration` API to fetch updated mobile form list
  /// and syncs doctype metadata for any doctypes that have been updated or are new.
  ///
  /// Throws if not authenticated or API call fails.
  Future<void> resyncMobileConfiguration() async {
    if (!_initialized) await initialize();
    await _metaService!.resyncMobileConfiguration();
  }

  /// After OAuth/API key login: fetch user info (mobile_auth.me) and apply permissions + locale.
  Future<void> _fetchUserInfoAndApply() async {
    final userInfo = await _authService!.fetchUserInfo();
    if (userInfo == null) return;
    await _permissionService!.saveFromLoginResponse(userInfo['permissions']);
    // New login = fresh permissions; drop any prior session's 403 skips
    // so the closure pull re-evaluates every doctype for this user.
    await _clearPermissionSkipSet();
    final lang = userInfo['language'] as String?;
    if (lang != null && lang.isNotEmpty) {
      await _translationService?.setLocale(lang);
    }
    await _persistOfflineFlagFromLogin(userInfo);
    // See login() — full meta sync runs unconditionally so online mode
    // also gets fresh field definitions / configuration. Tracked in
    // [_initialSyncFuture] so the bootstrap awaits it (no double-pull).
    _fireInitialSyncTracked();
    // mobile_auth.me returns a Frappe user document — 'name' is the user email.
    final name = userInfo['name'] as String?;
    if (name != null && name.isNotEmpty) {
      await _sessionUserService?.set(
        SessionUser(
          name: name,
          fullName: userInfo['full_name'] as String?,
          userImage: userInfo['user_image'] as String?,
          roles: ((userInfo['roles'] as List?) ?? [])
              .map((r) => r.toString())
              .where((r) => r.isNotEmpty)
              .toList(),
          userDefaults: ((userInfo['user_defaults'] as Map?) ?? {}).map(
            (k, v) => MapEntry(k.toString(), v.toString()),
          ),
          permissions: {},
          extras: {},
        ),
      );
    }
  }

  Future<void> _persistOfflineFlagFromLogin(
    Map<String, dynamic> response,
  ) async {
    final incoming = response['offline_enabled'] == true;
    // login() always fires `unawaited(_initialMetaAndDataSync())` immediately
    // after this. That path is the right place to run `_runUpgradeClosurePull`
    // because it first does `checkAndSyncDoctypes` + `resyncMobileConfiguration`,
    // which (re)hydrate the mobile-form list and entry-point `metaJson` rows.
    //
    // If we let `_applyOfflineFlag` fire its own unawaited closure pull here,
    // it races: the parallel pull starts BEFORE meta hydration completes, so
    // `closure()` reads stale/empty `doctype_meta` rows, can't expand to Link
    // targets, grabs the `SyncMutex`, and pulls only entry points. The
    // hydrated second closure pull (and SNF's own `pullSyncMany`) then both
    // see "Sync already in progress" and short-circuit — leaving every helper
    // doctype (State, District, Block, Village, …) unpulled offline.
    //
    // Suppress here; the post-login `_initialMetaAndDataSync` covers it.
    await _applyOfflineFlag(incoming, triggerUpgradePull: false);
  }

  /// Persists the new offline-mode flag and dispatches a mid-session
  /// transition when direction changes:
  ///
  /// - false → true: notifier flips, then [_runUpgradeClosurePull]
  ///   fires unawaited so this launch's `docs__*` tables get populated
  ///   without an app restart.
  /// - true → false: notifier flips, then
  ///   [OfflineTransitionService.runDrainAndWipe] fires unawaited; the
  ///   consumer's [OfflineTransitionGuard] (subscribed to the service
  ///   stream) shows progress / drain-failed UI as needed.
  /// - no change: persists `isPersisted=true` and returns.
  ///
  /// Persist failures (DB closed, etc.) are logged and swallowed; the
  /// notifier is not flipped and no transition fires when persistence
  /// failed, keeping session state and `sdk_meta` aligned.
  Future<void> _applyOfflineFlag(
    bool incoming, {
    bool triggerUpgradePull = true,
  }) async {
    if (_database == null || _modeNotifier == null) return;

    try {
      await SdkMetaDao(_database!.rawDatabase).writeOfflineMode(
        enabled: incoming,
        setAtMs: DateTime.now().millisecondsSinceEpoch,
      );
    } catch (e, st) {
      // ignore: avoid_print
      print('FrappeSDK: failed to persist offline_enabled — $e\n$st');
      return;
    }

    final previous = _modeNotifier!.value;
    final next = OfflineMode(enabled: incoming, isPersisted: true);

    // No direction change: sync isPersisted=true and exit.
    if (previous.enabled == next.enabled) {
      _modeNotifier!.value = next;
      return;
    }

    // Direction changed — flip notifier first so any concurrent service
    // call after this point sees the new mode.
    _modeNotifier!.value = next;

    if (next.enabled) {
      // false → true mid-session: kick the closure pull so this launch's
      // `docs__*` tables get populated without an app restart. Suppressed
      // when called from the login path (`_persistOfflineFlagFromLogin`
      // passes `triggerUpgradePull: false`), because login() already
      // fires `_initialMetaAndDataSync` which runs the same upgrade pull
      // *after* hydrating mobile-form metas — firing both races, with
      // the parallel one seeing stale `doctype_meta` rows and pulling
      // only entry points before the SyncMutex blocks the hydrated one.
      if (triggerUpgradePull) {
        unawaited(_runUpgradeClosurePull());
      }
    } else {
      // true → false: drain outbox + wipe docs__* tables. The existing
      // OfflineTransitionGuard subscribes to the stream and presents
      // progress / drain-failed UI.
      final transition = _offlineTransitionService;
      if (transition != null) {
        unawaited(transition.runDrainAndWipe());
      }
    }
  }

  @visibleForTesting
  Future<void> persistOfflineFlagFromLoginForTesting(
    Map<String, dynamic> response,
  ) => _persistOfflineFlagFromLogin(response);

  /// Builds a [SessionUser] from a login/OTP response and persists it.
  /// The login response uses `user` (not `name`) for the username.
  void _setSessionUserFromLoginResponse(Map<String, dynamic> response) {
    final name = (response['user'] as String?)?.trim();
    if (name == null || name.isEmpty) {
      // The response carries no user identity. Do NOT silently retain the
      // previously-persisted session user — that is how a partial/new login
      // could keep showing the prior account's name (SWF-2026-64870). Clear
      // it so the UI shows nothing rather than a stale different user.
      unawaited(_sessionUserService?.clear() ?? Future<void>.value());
      return;
    }
    _sessionUserService?.set(
      SessionUser(
        name: name,
        fullName: response['full_name'] as String?,
        roles: ((response['roles'] as List?) ?? [])
            .map((r) => r.toString())
            .where((r) => r.isNotEmpty)
            .toList(),
        userDefaults: {},
        permissions: {},
        extras: {},
      ),
    );
  }

  /// Internal: initial metadata + data sync for mobile doctypes.
  ///
  /// 1) Sync doctypes from login mobile_form_names (checkAndSyncDoctypes)
  /// 2) Resync configuration from server (mobile_auth.configuration)
  /// 3) Pull records for all mobile doctypes into the offline DB
  Future<void> _initialMetaAndDataSync() async {
    if (_metaService == null || _syncService == null) return;

    // Offline launch: every call below is pure-network and would block
    // on the HTTP timeout (~30s each, ~4 minutes total) before failing.
    // `_cachedOnline` was set during initialize() so reading it here is
    // race-free.
    if (!_cachedOnline) return;

    // Clear any prior boot error so the host UI can drop a stale banner
    // before we probe again.
    _syncStateNotifier?.clearLastError();

    // Flip `isInitialSync: true` for the whole boot/login data-pull so
    // any host UI subscribed to `state$` (SyncStatusBar, custom banners)
    // can render a "Syncing…" indicator while the closure pull runs.
    // The flag is reset by [_setInitialSyncFlag] at every exit point
    // below so it never sticks across early returns or thrown errors.
    final initialSyncNotifier = _syncStateNotifier;
    _setInitialSyncFlag(initialSyncNotifier, true);

    try {
      // Short-timeout probe: if the configured base URL is wrong or the
      // server is down, this fails in ~10s instead of ~93s. Bailing here
      // also skips the long-timeout downstream calls (meta, config,
      // closure pull) that would chain another ~90s wait each.
      await _permissionService?.syncFromApi(
        timeout: const Duration(seconds: 10),
      );
    } on NetworkException catch (e, st) {
      _syncStateNotifier?.recordLastError(
        SyncErrorSummary(
          code: 'network',
          message: e.message,
          at: DateTime.now(),
        ),
      );
      // ignore: avoid_print
      print('FrappeSDK: boot sync — server unreachable: $e\n$st');
      _setInitialSyncFlag(initialSyncNotifier, false);
      return;
    } catch (e, st) {
      _syncStateNotifier?.recordLastError(
        SyncErrorSummary(
          code: 'permissions',
          message: e.toString(),
          at: DateTime.now(),
        ),
      );
      // ignore: avoid_print
      print('FrappeSDK: permissions.syncFromApi failed — $e\n$st');
      // Non-network failure: continue with other steps so a partial
      // outage (e.g. one method 500) doesn't block the rest of boot.
    }

    try {
      await _translationService?.loadTranslations('en');
    } catch (e, st) {
      // ignore: avoid_print
      print('FrappeSDK: translations.loadTranslations failed — $e\n$st');
    }

    try {
      await _metaService!.checkAndSyncDoctypes();
    } catch (e, st) {
      // ignore: avoid_print
      print('FrappeSDK: meta.checkAndSyncDoctypes failed — $e\n$st');
    }

    try {
      await _metaService!.resyncMobileConfiguration();
    } catch (e, st) {
      // ignore: avoid_print
      print('FrappeSDK: meta.resyncMobileConfiguration failed — $e\n$st');
    }

    // Online mode stops here — closure pull is offline-only.
    if (!_offlineMode.enabled) {
      _setInitialSyncFlag(initialSyncNotifier, false);
      return;
    }

    try {
      await _runUpgradeClosurePull();
    } finally {
      _setInitialSyncFlag(initialSyncNotifier, false);
    }
  }

  /// Toggles [SyncState.isInitialSync] when [notifier] is non-null. Used
  /// by [_initialMetaAndDataSync] to bracket the first-pull window so any
  /// host UI subscribed to `state$` can render a "Syncing…" indicator
  /// without leaking the flag across early-return paths.
  void _setInitialSyncFlag(SyncStateNotifier? notifier, bool value) {
    if (notifier == null) return;
    notifier.value = notifier.value.copyWith(isInitialSync: value);
  }

  /// Pulls every doctype in the closure of the user's mobile-form entry
  /// points, skipping child doctypes (they ride along inside parents) and
  /// doctypes the user can't read.
  ///
  /// Idempotent — pull cursors mean re-running is cheap. Per-doctype
  /// failures are logged and skipped. Used by both [_initialMetaAndDataSync]
  /// (initial returning-user sync) and [_applyOfflineFlag] (mid-session
  /// upgrade after the offline_enabled flag flips false → true).
  /// Returns the set of doctypes deferred by SIG-2 (push was active during
  /// pull). Callers that care (SyncController) re-pull those doctypes after
  /// push completes.
  Future<Set<String>> _runUpgradeClosurePull() async {
    if (_metaService == null || _syncService == null || _pullEngine == null) {
      return const <String>{};
    }
    // Block on any pending offline→online drain — its wipe phase drops
    // every `docs__*` table, which would clobber rows this pull is
    // about to insert. In the normal trigger path the offline-mode
    // gate in [_initialMetaAndDataSync] short-circuits before we ever
    // get here, so this await is a defensive belt-and-braces.
    final drain = _pendingDrain;
    if (drain != null) {
      try {
        await drain;
      } catch (e, st) {
        // Drain failure is surfaced via the transition stream; we just
        // need to know it has settled before writing to per-doctype tables.
        // Log so the failure mode is visible at the boot path too.
        // ignore: avoid_print
        print('FrappeSDK: pending drain awaited with error — $e\n$st');
      }
    }
    try {
      final onlineCheck = _isOnlineOverrideForTesting ?? _syncService!.isOnline;
      if (!await onlineCheck()) return const <String>{};
      final entryPoints = await _metaService!.getMobileFormDoctypeNames();
      final closure = await _metaService!.closure(entryPoints);

      // Create per-doctype mirror tables BEFORE the pull writes into them.
      // Without this, PullEngine.applyPageInTxn crashes with
      // `no such table: docs__<doctype>` for any doctype whose schema
      // hasn't been created yet (the per-doctype table create path is
      // owned by saveDocument / ensureSchemaForClosure — neither of which
      // ran during the SDK's auto-fired initial sync before this fix).
      // SNF's own runSnfPostSdkSync also calls ensureSchemaForClosure as
      // belt-and-suspenders; this call is idempotent.
      if (_repository != null) {
        final metasByDoctype = <String, DocTypeMeta>{};
        for (final dt in closure.doctypes) {
          try {
            metasByDoctype[dt] = await _metaService!.getMeta(dt);
          } catch (e, st) {
            // ignore: avoid_print
            print('FrappeSDK: closure pull — getMeta($dt) failed — $e\n$st');
          }
        }
        try {
          await _repository!.ensureSchemaForClosure(
            metas: metasByDoctype,
            childDoctypes: closure.childDoctypes,
          );
        } catch (e, st) {
          // ignore: avoid_print
          print(
            'FrappeSDK: closure pull — ensureSchemaForClosure failed — $e\n$st',
          );
        }
      }

      // Doctypes that returned a hard 403 on a prior pull. Excluded below
      // so the app stops re-attempting framework/system doctypes the
      // surveyor cannot read on every sync. `canRead` alone can't catch
      // these — it returns `true` by default for any doctype with no
      // cached permission row (which is exactly the framework doctypes),
      // so they'd otherwise pass the filter and 403 again each sync.
      final entryPointSet = entryPoints.toSet();
      // Only ACTIVE skips (within their revisit TTL) are excluded — an
      // expired skip falls out so a transient-403 doctype gets retried.
      final skipped = _database != null
          ? await SdkMetaDao(_database!.rawDatabase).readActiveSkippedDoctypes(
              nowMs: DateTime.now().toUtc().millisecondsSinceEpoch,
            )
          : const <String>{};

      final pullable = <String>{};
      for (final doctype in closure.doctypes) {
        if (closure.childDoctypes.contains(doctype)) continue;
        // GUARDRAIL: never prune a mobile-form / manifest entry point via
        // the skip set — those are the surveyor's actual forms and must
        // always be attempted. The skip set only prunes closure-only
        // (Link-target) dependency doctypes.
        if (!entryPointSet.contains(doctype) && skipped.contains(doctype)) {
          continue;
        }
        if (_permissionService != null &&
            !await _permissionService!.canRead(doctype)) {
          continue;
        }
        pullable.add(doctype);
      }
      if (pullable.isEmpty) return const <String>{};
      // Hold the SyncMutex for the entire closure pull so concurrent
      // single-doctype callers (pullSync, pullSyncWaiting) serialise
      // behind it — same contract as the former pullSyncMany call path.
      return await _syncService!.protect(
        () => _pullEngine!.run(closure, allowedDoctypes: pullable),
      );
    } catch (e, st) {
      // ignore: avoid_print
      print('FrappeSDK: closure pull failed — $e\n$st');
      return const <String>{};
    } finally {
      // Guard against the controller being closed mid-boot (dispose): now
      // that the boot sync is unawaited, a StateError here would escape as
      // an unhandled async error.
      final ctrl = _syncCompleteController;
      if (ctrl != null && !ctrl.isClosed) ctrl.add(null);
    }
  }

  /// Adapter for `SyncController.runPull`. Propagates the SIG-2 deferred set
  /// from PullEngine so SyncController can re-pull those doctypes after push.
  Future<Set<String>> _runPullForController() => _runUpgradeClosurePull();

  /// Adapter for `SyncController.runPullForDoctypes`. Routes a targeted
  /// re-pull through `SyncService.pullSyncMany` for SIG-2 deferred doctypes
  /// after push completes.
  Future<void> _runPullForDoctypesViaController(Set<String> doctypes) async {
    if (doctypes.isEmpty) return;
    await _syncService?.pullSyncMany(doctypes: doctypes.toList());
  }

  /// Public, awaitable entrypoint to the closure pull that the login paths
  /// fire in the background. Delegates to the SAME [_runUpgradeClosurePull]
  /// body, so a bootstrap screen can
  /// `await (sdk.initialSyncFuture ?? sdk.runClosurePull())`:
  /// - if a login-fired sync is in flight, [initialSyncFuture] is awaited and
  ///   NO second pull starts (avoids a mutex double-pull that would ~2x
  ///   first-sync time);
  /// - otherwise (e.g. Retry, or a path that never fired one) a fresh pull
  ///   starts here, resuming cheaply from the per-page keyset cursors.
  ///
  /// Do NOT substitute [forcePullAll] for this: that helper EXCLUDES entry
  /// points and CLEARS cursors (a from-scratch master/helper refresh), which
  /// is the wrong shape for a first-run bootstrap that must pull Member +
  /// geo masters WITH resume. Returns the SIG-2 deferred set (push active
  /// during pull); never throws.
  Future<Set<String>> runClosurePull() => _runUpgradeClosurePull();

  @visibleForTesting
  Future<Set<String>> runUpgradeClosurePullForTesting() =>
      _runUpgradeClosurePull();

  @visibleForTesting
  void injectPullEngineForTesting(PullEngine engine) {
    _pullEngine = engine;
  }

  @visibleForTesting
  void overrideIsOnlineForTesting(Future<bool> Function() fn) {
    _isOnlineOverrideForTesting = fn;
  }

  /// Test seam. Reproduces the exact fire-and-forget shape [_doInitialize]
  /// uses to defer the boot-time initial sync — assigns the result of
  /// [syncFn] to [_initialSyncFuture] / [initialSyncFuture] and marks it
  /// `unawaited` — but takes an injectable [syncFn] instead of hard-wiring
  /// the real (network + platform-channel bound) [_initialMetaAndDataSync].
  /// This lets tests assert the non-blocking ordering deterministically
  /// (via a caller-controlled Completer) without needing FlutterSecureStorage
  /// / AppDatabase.getInstance / ConnectivityWatcher.production test doubles,
  /// none of which exist in this SDK today.
  @visibleForTesting
  void deferInitialSyncForTesting(Future<void> Function() syncFn) {
    _initialSyncFuture = syncFn();
    unawaited(_initialSyncFuture!);
  }

  /// Re-pulls every helper, master, and reference doctype in the closure from
  /// scratch by clearing their pull cursors first. Entry-point mobile-form
  /// doctypes and child-table doctypes are excluded — entry-points are managed
  /// by the normal sync cycle; child tables ride along inside their parents.
  ///
  /// No-ops silently if the SDK isn't initialized (`_metaService`,
  /// `_syncService`, or `_database` is null). Per-doctype failures are logged
  /// and skipped. Emits to [syncComplete$] when finished so the home screen
  /// refreshes its counts.
  Future<void> forcePullAll() async {
    if (_metaService == null || _syncService == null || _database == null) {
      return;
    }
    try {
      final entryPoints = await _metaService!.getMobileFormDoctypeNames();
      final entryPointSet = entryPoints.toSet();
      final closure = await _metaService!.closure(entryPoints);
      final pullable = <String>[];
      for (final doctype in closure.doctypes) {
        if (entryPointSet.contains(doctype)) continue;
        if (closure.childDoctypes.contains(doctype)) continue;
        if (_permissionService != null &&
            !await _permissionService!.canRead(doctype)) {
          continue;
        }
        pullable.add(doctype);
      }
      if (pullable.isEmpty) {
        _syncCompleteController?.add(null);
        return;
      }
      // Cursor reset must happen before the parallel batch so each worker
      // reads a freshly-cleared cursor and re-fetches the entire dataset.
      // Cheap (one UPDATE per doctype) so a sequential pre-pass is fine.
      final dao = _database!.doctypeMetaDao;
      for (final doctype in pullable) {
        try {
          await dao.clearLastOkCursor(doctype);
        } catch (e, st) {
          // ignore: avoid_print
          print(
            'FrappeSDK: forcePullAll cursor-clear($doctype) failed — $e\n$st',
          );
        }
      }
      final results = await _syncService!.pullSyncMany(doctypes: pullable);
      for (final entry in results.entries) {
        final err = entry.value.error;
        if (err != null && err.isNotEmpty) {
          // ignore: avoid_print
          print('FrappeSDK: forcePullAll(${entry.key}) failed — $err');
        }
      }
    } catch (e, st) {
      // ignore: avoid_print
      print('FrappeSDK: forcePullAll failed — $e\n$st');
    }
    _syncCompleteController?.add(null);
  }

  /// Releases the per-instance services this SDK owns and resets
  /// [_initialized] so a follow-up [initialize] rebuilds cleanly.
  ///
  /// Lifecycle contract:
  /// - The instance is REUSABLE after dispose — call [initialize] again.
  /// - References handed out by getters before dispose (e.g. cached
  ///   `sessionUserService`, `sessionUser$`) point at services whose
  ///   `StreamController` is closed; consumers MUST drop those refs and
  ///   re-fetch from the SDK after the next [initialize].
  /// - Calling getters between [dispose] and a fresh [initialize] throws
  ///   the same `Exception` they already raise when `!_initialized`
  ///   (e.g. `sessionUserService` getter at lines 367–371).
  /// - Idempotent — safe to call multiple times.
  /// - [AppDatabase] is a per-app process singleton (via
  ///   [AppDatabase.getInstance]); we drop our reference but never call
  ///   `close()` on it because the next [initialize] would re-use the
  ///   same underlying database handle.
  Future<void> dispose() async {
    // Tear down owned services that hold StreamControllers / subscriptions
    // first, so their listeners stop firing into nulled refs below.
    await _connectivitySub?.cancel();
    await _connectivityWatcher?.dispose();
    await _sessionUserService?.dispose();
    await _offlineTransitionService?.dispose();

    // ① Drain in-flight pull BEFORE closing the notifier it writes to.
    // _pendingDrain may hold a PullEngine.run() still calling
    // notifier.value = … on every page. Closing the notifier first causes
    // every remaining write to throw StateError on the closed StreamController.
    final pending = _pendingDrain;
    if (pending != null) {
      try {
        await pending;
      } catch (e, st) {
        debugPrint(
          'FrappeSDK.dispose: pendingDrain still failing at teardown — '
          '$e\n$st',
        );
      }
    }

    // ② Now safe to close — no pull worker is still writing to these.
    await _syncStateNotifier?.close();
    await _syncCompleteController?.close();

    // Null every per-instance ref so the GC can reclaim the dependency
    // graph (services, engines, pools, queries). AppDatabase is a process
    // singleton; we drop the ref but the handle stays open for the next
    // initialize().
    _client = null;
    _database = null;
    _authService = null;
    _metaService = null;
    _repository = null;
    _permissionService = null;
    _translationService = null;
    _syncService = null;
    _resolver = null;
    _linkOptionService = null;
    _syncController = null;
    _pushEngine = null;
    _pullEngine = null;
    _pushPool = null;
    _pullPool = null;
    _syncStateNotifier = null;
    _sessionUserService = null;
    _offlineTransitionService = null;
    _modeNotifier = null;
    _syncCompleteController = null;
    _pendingDrain = null;
    _connectivitySub = null;
    _connectivityWatcher = null;
    _mobileUuid = null;

    _initialized = false;
  }
}
