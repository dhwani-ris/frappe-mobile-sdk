import 'dart:async';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../api/client.dart';
import '../api/create_idempotency.dart' show isResolvedExisting;
import '../api/exceptions.dart';
import '../api/utils.dart';
import '../database/schema/system_columns.dart' show nestedSetFieldNames;
import '../utils/translate.dart';
import '../models/doc_field.dart';
import '../models/doc_type_meta.dart';
import '../models/document.dart';
import '../models/link_filter_result.dart';
import '../models/session_user.dart';
import '../models/outbox_row.dart';
import '../models/workflow_transition.dart';
import '../services/link_option_service.dart';
import '../services/meta_service.dart';
import '../models/image_pick_source.dart';
import '../services/media_resolver.dart';
import '../services/location_readiness.dart';
import '../services/mobile_creation_capture.dart';
import '../services/offline_repository.dart';
import '../services/sync_controller.dart';
import '../services/sync_service.dart';
import '../services/workflow_service.dart';
import '../sync/three_way_merge.dart';
import '../utils/create_attempts.dart';
import '../utils/mobile_creation_stamp.dart';
import '../utils/unloaded_values.dart';
import '../utils/uuid_pattern.dart';
import 'widgets/screen_helpers.dart';
import 'widgets/location_required_barrier.dart';
import 'widgets/pending_field_work.dart' show FieldWorkWaitScope;
import 'widgets/sync_error_banner.dart';
import 'widgets/form_builder.dart'
    show
        FrappeFormBuilder,
        FrappeFormStyle,
        FormBuilderMode,
        OnButtonPressedCallback,
        FieldChangeHandler,
        FormValidator;
import 'form/form_controller.dart' show FormController;
import 'widgets/fields/field_factory.dart' show FieldFactory;
import '../utils/attachment_paths.dart';
import '../utils/sdk_log.dart';

/// Bound on the connect/headers phase of a media fetch.
const Duration _mediaFetchConnectTimeout = Duration(seconds: 30);

/// Bound on the gap between two body chunks of a media fetch.
///
/// Deliberately per-chunk rather than a total deadline: a 25 MB attachment over
/// a slow rural link is legitimate and must be allowed to finish, while a
/// connection that goes silent mid-body must not hang the resolve forever.
const Duration _mediaFetchStallTimeout = Duration(seconds: 30);

/// The GET request the media resolver's fetcher sends for a file [value], or
/// null when the value is not a fetchable URL.
///
/// The session [headers] go to the Frappe origin only ([authHeadersForUrl]). A
/// file value can be an absolute URL on object storage or a CDN; sending the
/// token there leaks it to a third party, and the store rejects the request.
@visibleForTesting
http.Request? mediaFetchRequest(
  String value, {
  required String? baseUrl,
  required Map<String, String> headers,
}) {
  final url = frappeFileFetchUrl(value, baseUrl);
  if (url == null || !url.startsWith('http')) return null;
  return http.Request('GET', Uri.parse(url))
    ..headers.addAll(authHeadersForUrl(url, headers, baseUrl) ?? const {});
}

/// What the media resolver's fetcher downloads for a file [value]: the body of
/// [mediaFetchRequest], capped at [cap] bytes, or null when the value is not a
/// fetchable URL, the server refuses it, or the fetch fails.
///
/// [newClient] is a test seam; each fetch gets its own client, closed once the
/// body has been read.
@visibleForTesting
Future<List<int>?> fetchMediaBytes(
  String value, {
  required String? baseUrl,
  required Map<String, String> headers,
  http.Client Function() newClient = http.Client.new,
  int cap = kDefaultMaxMediaFetchBytes,
}) async {
  if (frappeFileFetchUrl(value, baseUrl)?.startsWith('http') != true) {
    return null;
  }
  http.Client? client;
  try {
    final request = mediaFetchRequest(
      value,
      baseUrl: baseUrl,
      headers: headers,
    )!;
    client = newClient();
    final res = await client.send(request).timeout(_mediaFetchConnectTimeout);
    if (res.statusCode < 200 || res.statusCode >= 300) return null;

    // Awaited: returning the future from inside `try` would let `finally`
    // close the client while the body is still streaming, and an error from
    // the read would escape the `catch`.
    return await readCappedMediaBody(res, cap: cap, label: value);
  } catch (e, st) {
    sdkLog('fetchMediaBytes($value) failed — $e\n$st');
    return null;
  } finally {
    client?.close();
  }
}

/// Accumulates [res]'s body, refusing anything over [cap] and giving up if the
/// stream goes quiet for [stallTimeout]. Returns null on refusal or stall.
///
/// Extracted from `FormScreen._fetchMediaBytes` so the guard rails are testable
/// without standing up a whole screen: the method builds its own `http.Client`,
/// which leaves no seam for a hung-server test. [label] appears only in logs.
///
/// Two ceilings, because they catch different things: `Content-Length` refuses
/// an oversized body before a single chunk is read, and the accumulate loop
/// re-checks as it goes, because a chunked response declares no length and a
/// server may under-report.
///
/// The stall bound is per-CHUNK, not a total deadline. A legitimately slow
/// 25 MB download on a rural link must be allowed to finish; a connection that
/// dies mid-body must not hang forever. The caller's `send` timeout covers only
/// the connect/headers phase — once the response object exists it is satisfied,
/// so before this bound a stalled stream left the resolve future permanently
/// unresolved and the widget stuck on a spinner. `AttachField`'s own downloader
/// already guarded this the same way (`_AttachViewButtonState.stallTimeout`).
@visibleForTesting
Future<List<int>?> readCappedMediaBody(
  http.StreamedResponse res, {
  required int cap,
  String label = '',
  Duration stallTimeout = _mediaFetchStallTimeout,
}) async {
  final declared = res.contentLength;
  if (declared != null && declared > cap) {
    sdkLog(
      'readCappedMediaBody($label): Content-Length $declared exceeds the '
      '$cap byte cap — not fetched',
    );
    return null;
  }

  final bytes = <int>[];
  try {
    await for (final chunk in res.stream.timeout(stallTimeout)) {
      bytes.addAll(chunk);
      if (bytes.length > cap) {
        sdkLog(
          'readCappedMediaBody($label): body exceeded the $cap byte cap '
          'mid-stream — aborted',
        );
        return null;
      }
    }
  } on TimeoutException catch (e) {
    sdkLog('readCappedMediaBody($label): stalled mid-body — $e');
    return null;
  }
  return bytes;
}

/// Visual customization for [FormScreen] action area.
class FormScreenStyle {
  final Color? appBarBackgroundColor;
  final ButtonStyle? saveButtonStyle;
  final Color? deleteIconColor;

  const FormScreenStyle({
    this.appBarBackgroundColor,
    this.saveButtonStyle,
    this.deleteIconColor,
  });
}

/// Screen for displaying and editing a Frappe document form.
/// When [api] is set, CRUD is done directly on the server then local repo is updated.
class FormScreen extends StatefulWidget {
  final DocTypeMeta meta;
  final Document? document;
  final OfflineRepository repository;
  final SyncService? syncService;
  final LinkOptionService? linkOptionService;
  final MetaService? metaService;

  /// When set, save/delete go to server first; local repo is updated after success.
  final FrappeClient? api;
  final Function()? onSaveSuccess;

  /// DEVICE identity callback — one value per install.
  ///
  /// No longer used to fill `mobile_uuid`, which is per-DOCUMENT; doing so
  /// stamped every document created on a device with one value. Kept so
  /// existing hosts still compile, and because device identity is a
  /// legitimate thing to pass — it is simply not this field.
  @Deprecated(
    'Not used for mobile_uuid: that is per-document identity, this is '
    'per-install. Remove the argument; FormScreen mints a document uuid '
    'itself. Will be removed in the next major.',
  )
  final Future<String?> Function()? getMobileUuid;

  /// Optional form style (overrides the default style used by FrappeFormBuilder).
  final FrappeFormStyle? style;

  /// Force read-only mode (no editing, no save/delete).
  final bool readOnly;

  /// Explicit permission flags for save/delete buttons. If null, defaults to allowed.
  final bool? canSave;
  final bool? canDelete;

  /// If set, doctype label and field labels are translated (e.g. sdk.translations.translate).
  final String Function(String)? translate;

  /// Optional pre-filled data for new documents (overrides document?.data when document is null).
  final Map<String, dynamic>? initialData;

  /// Captures `mobile_created_at` / `mobile_latitude_longitude` when a NEW
  /// record is started — see [MobileCreationCapture]. Defaults to a real
  /// capture, which reads GPS and so requests location permission the moment a
  /// new-record form opens. Inject a custom instance to control the clock or
  /// the location source (tests do), and note that the values are written only
  /// when the DocType actually declares those fields, so a server without
  /// `mobile_control` is unaffected either way.
  final MobileCreationCapture? creationCapture;

  /// The signed-in user, for `__user`, `user` and `user_fullname` defaults on
  /// a new document. Pass `FrappeSDK.sessionUser`; null leaves those fields
  /// unset for the server to fill on insert.
  final SessionUser? sessionUser;

  /// Forwarded to [FrappeFormBuilder.roundNumbersOnSave], and to the
  /// [FormController] this screen creates in [FormBuilderMode.reactive]. Off by
  /// default, which saves numbers as entered.
  final bool roundNumbersOnSave;

  /// Optional callback when a Button field is pressed. Override to implement client-script logic
  /// (API calls, dialogs, form updates). When null, default behavior applies: if [field.options]
  /// has a server method path, it is called; otherwise a message is shown.
  final OnButtonPressedCallback? onButtonPressed;

  /// Called when a field value changes. Returns computed field patches (for hidden computed fields).
  final FieldChangeHandler? onFieldChange;

  /// Called before save with the current form data. Return a non-null error
  /// message to block the save; return null to allow it to proceed. Use this
  /// for DB-independent rules so the user sees errors at save-time, not
  /// sync-time.
  final FormValidator? validator;

  /// Optional builder for runtime link filters. Called during link option resolution.
  final LinkFilterBuilder? Function(String doctype, String fieldname)?
  getLinkFilterBuilder;

  /// LEGACY mode only — forwarded to [FrappeFormBuilder.cascadeProgrammaticChanges].
  /// When true, a value set by an [onFieldChange] handler's patch re-fires that
  /// field's own change pipeline (Frappe `set_value` parity). Ignored in
  /// [FormBuilderMode.reactive]. Default `false`.
  final bool cascadeProgrammaticChanges;

  /// When true (default), use LinkFieldCoordinator for sequenced link option loading.
  final bool useLinkFieldCoordinator;

  /// Optional visual customization for AppBar/action buttons.
  final FormScreenStyle? screenStyle;

  /// Imperative sync surface for the persistent in-form sync error
  /// banner. When non-null and the document already has stuck outbox
  /// rows (failed/blocked/conflict), a banner above the form lets the
  /// user expand details and tap `Retry`. When null the banner is
  /// suppressed entirely — useful in tests or hosting paths that have
  /// no push engine wired.
  final SyncController? syncController;

  final void Function(void Function() submit)? registerSubmit;
  final bool hideAppBarActions;

  /// When false, the workflow header shows the state chip only (no Actions
  /// button) and workflow transitions are not loaded. Default true.
  final bool showWorkflowActions;
  final void Function(bool isSaving)? onSaveStateChanged;
  final void Function(bool isDirty)? onFormDirtyChanged;
  final Widget? bottomNavigationBar;

  /// State-management path passed to the underlying [FrappeFormBuilder].
  /// Defaults to legacy; set [FormBuilderMode.reactive] for per-field rebuilds.
  final FormBuilderMode mode;

  /// Optional app-owned [FormController] (reactive mode). If null in reactive
  /// mode, FormScreen creates one, exposes it via [onControllerReady], and
  /// disposes it. If provided, the app owns + disposes it.
  final FormController? controller;

  /// Called once with the resolved controller (reactive mode) so the app can
  /// read/listen/mutate form state directly.
  final void Function(FormController controller)? onControllerReady;

  /// Optional factory for rendering custom field widgets, forwarded to the
  /// underlying [FrappeFormBuilder] (which already supports it). Lets hosts
  /// supply an app-specific [FieldFactory] subclass to override field types.
  final FieldFactory? customFieldFactory;

  /// Synchronous last-known connectivity, forwarded to Attach/Image fields.
  /// When it returns false, an offline pick is stored as a durable local path
  /// and queued at save instead of being uploaded inline. When null, fields
  /// attempt the upload and fall back to the local path if it fails — so
  /// correctness holds even if the host does not supply this.
  final bool Function()? isOnline;

  /// Host hook choosing which sources image fields offer — gallery, camera, or
  /// both. Global across doctypes and fields, and read live so a host can flip
  /// it from a setting without rebuilding. Null means both.
  final ImagePickSource Function()? imagePickSource;

  const FormScreen({
    super.key,
    required this.meta,
    this.document,
    required this.repository,
    this.syncService,
    this.linkOptionService,
    this.metaService,
    this.api,
    this.onSaveSuccess,
    this.getMobileUuid,
    this.style,
    this.readOnly = false,
    this.canSave,
    this.canDelete,
    this.translate,
    this.initialData,
    this.creationCapture,
    this.sessionUser,
    this.roundNumbersOnSave = false,
    this.onButtonPressed,
    this.onFieldChange,
    this.validator,
    this.getLinkFilterBuilder,
    this.cascadeProgrammaticChanges = false,
    this.useLinkFieldCoordinator = true,
    this.screenStyle,
    this.syncController,
    this.registerSubmit,
    this.hideAppBarActions = false,
    this.showWorkflowActions = true,
    this.onSaveStateChanged,
    this.onFormDirtyChanged,
    this.bottomNavigationBar,
    this.mode = FormBuilderMode.legacy,
    this.controller,
    this.onControllerReady,
    this.customFieldFactory,
    this.isOnline,
    this.imagePickSource,
  });

  @override
  State<FormScreen> createState() => _FormScreenState();
}

class _FormScreenState extends State<FormScreen> with WidgetsBindingObserver {
  bool _isSaving = false;
  String? _errorMessage;
  void Function()? _triggerSubmit;

  /// This form's DOCUMENT identity, minted once and stable for the life of the
  /// screen — including across every failed save and retry the operator makes.
  ///
  /// That stability is the entire point. It is the same property the offline
  /// path gets for free: there, `mobile_uuid` is minted into the local row and
  /// IS its primary key, so every push retry carries the same value and the
  /// server's unique index rejects the twin. Offline has never duplicated
  /// because of this, not because that path is more careful. A uuid minted per
  /// ATTEMPT would restore the duplicate exactly.
  ///
  /// Deliberately NOT `FrappeSDK.getMobileUuid()`, which this screen used to
  /// call here. That returns the DEVICE identity — one value per install, read
  /// once from secure storage and memoised — so it stamped every document
  /// created on a device with the same `mobile_uuid`. `mobile_uuid` carries a
  /// UNIQUE index on most doctypes, which makes the second online create from
  /// an install a duplicate-key failure; on a site without the index it instead
  /// makes every document claim one identity, which also defeats the pull
  /// path's uuid adoption. The two meanings share a name and are not
  /// interchangeable: device identity answers "which install", document
  /// identity answers "which document".
  String _newDocumentMobileUuid = const Uuid().v4();

  /// Ends the current new-document identity and starts a fresh one.
  ///
  /// A SUCCESSFUL create ends the document; this screen does not end with it.
  /// Neither save branch pops — both set the baseline, clear the dirty flag,
  /// say "Saved successfully" and leave the form up, populated and editable,
  /// with `widget.document` still null because nothing swaps it. So the next
  /// Save from the same screen is a NEW record, and must not reuse the key of
  /// the one already written.
  ///
  /// Reusing it was worse than a duplicate: the pre-flight lookup would find
  /// the first document and return it, `applyServerDocument` would then write
  /// the SECOND record's values into the FIRST record's local row, and the
  /// screen would report success — leaving the local cache and the server
  /// disagreeing until the next pull silently discarded the operator's work.
  /// Offline had the same shape without the guard, because the uuid IS the
  /// local row's primary key there.
  ///
  /// "Stable across retries" means stable across retries OF ONE DOCUMENT. That
  /// is the whole contract, and a completed create is where one document stops.
  void _startNewDocumentIdentity() {
    _newDocumentMobileUuid = const Uuid().v4();
    _createAttempts = CreateAttempts();
  }

  /// The `mobile_uuid` this save must carry.
  ///
  /// An existing record is locked to its `localId`: that is system-owned
  /// metadata, and letting a form payload override it forks lineage, stranding
  /// the original `docs__` row and its outbox entry.
  String get _documentMobileUuid =>
      widget.document?.localId ?? _newDocumentMobileUuid;

  /// Test seam for the identity rule B1 turns on. Exposed because the rule is
  /// only meaningful as the REAL screen applies it: a test that re-implements
  /// the rule passes whether or not this screen still calls it, which is how
  /// the first regression guard came to pin a replica of the fix instead of
  /// the fix.
  @visibleForTesting
  String get documentMobileUuidForTesting => _documentMobileUuid;

  List<WorkflowTransition>? _workflowTransitions;
  bool _workflowLoading = false;
  Map<String, dynamic>? _workflowUpdatedDocData;

  /// The document after the last save or workflow action on this screen, as the
  /// server returned it or as the device stored it. Null before the first one.
  /// The next save builds on it, and sends its `modified`.
  Map<String, dynamic>? _savedDocData;

  /// The form's values in the last save that succeeded. The form still shows
  /// them, so the next save must not send one back over a value that has changed
  /// since.
  Map<String, dynamic>? _lastSubmitted;

  /// The name of a document that this screen has created from a record of the
  /// device; `widget.document` does not know it yet.
  String? _createdName;

  String? get _serverName {
    final known = widget.document?.serverId ?? _createdName;
    if (known != null || !_savedByName) return known;
    final name = widget.document?.data['name'];
    return name is String && name.isNotEmpty ? name : null;
  }

  /// Whether the saves of this host in online mode went through
  /// [OfflineRepository.saveDocument] up to 2.0.0-beta.5, because its
  /// SyncService is in online mode too. That updated the document by the `name`
  /// in its values, left a submittable one a draft and kept no copy on the
  /// device. Hosts rely on it. For the others, a `name` in the values can be
  /// that of the record they were copied from.
  bool get _savedByName =>
      widget.syncService != null && !widget.syncService!.offlineMode.enabled;

  late CreateAttempts _createAttempts = CreateAttempts(
    stored: widget.document?.data,
  );
  late WorkflowService? _workflowService;

  /// Stuck outbox rows (failed/blocked/conflict) for `widget.document`,
  /// or empty when the document is new or has no errors. Loaded from the
  /// repo in [initState] / [didUpdateWidget] and refreshed on lifecycle
  /// resume + after a Retry tap so the banner reflects the latest state.
  List<OutboxRow> _syncErrorRows = const [];

  /// `pending_attachments.id` → durable local path for this document, so
  /// Attach/Image fields can preview a `pending:<id>` value (offline pick not
  /// yet uploaded) from its local copy. Reloaded wherever the document
  /// (re)loads — initState / didUpdateWidget / resume / after save — so it
  /// never goes stale against the field markers.
  Map<int, String> _pendingAttachmentPaths = const {};

  /// Resolves an attach-field value to a local file for preview. Built once per
  /// screen so the memoised futures inside the field widgets stay stable across
  /// rebuilds. Null when there is no API client to fetch through — the fields
  /// then fall back to their previous network-only behaviour.
  MediaResolver? _mediaResolver;

  /// Fetches the bytes behind a stored attach value, with auth. Returns null on
  /// any failure: a media fetch must never break form rendering.
  ///
  /// STREAMED rather than buffered, and bounded twice, because this is the only
  /// place that sees the response before it occupies memory:
  ///
  /// 1. `Content-Length`, when the server sends one, refuses an oversized body
  ///    without reading a single chunk.
  /// 2. The accumulate loop re-checks as it goes, because a chunked response has
  ///    no declared length and a server may under-report.
  ///
  /// [MediaResolver.maxFetchBytes] repeats the ceiling, but by the time it runs
  /// the allocation has already happened — its job is to keep an oversized body
  /// out of the cache, not out of RAM. The device floor here is API 26, where a
  /// single unbounded attachment can take the process down.
  Future<List<int>?> _fetchMediaBytes(String value) async {
    final api = widget.api;
    if (api == null) return null;
    return fetchMediaBytes(
      value,
      baseUrl: api.baseUrl,
      headers: api.requestHeaders,
    );
  }

  void _buildMediaResolver() {
    if (widget.api == null) {
      _mediaResolver = null;
      return;
    }
    _mediaResolver = widget.repository.mediaResolver(
      fetch: _fetchMediaBytes,
      isOnline: () => widget.isOnline?.call() ?? true,
    );
  }

  /// Mobile creation metadata for a brand-new record: the moment the user
  /// asked for it, plus the in-flight location read started at that moment.
  ///
  /// Non-null ONLY for a new record (`widget.document == null` at init). That
  /// is what makes an edit-save incapable of re-stamping: [_handleSubmit] has
  /// nothing to write, so whatever the local row already holds survives.
  PendingCreationMeta? _creationMeta;

  /// The capture used for this form's parent record AND handed to child tables
  /// so a new child row gets its own stamps. Resolved once so both share one
  /// instance. Constructing it reads nothing — GPS is touched only by `begin()`,
  /// and both call sites gate that on the relevant meta declaring the fields.
  late final MobileCreationCapture _capture =
      widget.creationCapture ?? MobileCreationCapture();

  /// Non-null while a new record is BLOCKED because the device cannot locate
  /// it. Drives [LocationRequiredBarrier] over the form body.
  LocationReadiness? _locationBlock;

  /// True while an OS prompt / settings hop is in flight, so the barrier's
  /// button cannot be double-fired.
  bool _locationBusy = false;

  /// Baseline form data for dirty check. When current form data differs, show Save.
  Map<String, dynamic>? _baselineFormData;

  /// Drives the AppBar Save button visibility. Held in a [ValueNotifier]
  /// (not in `setState`) because `_onFormDataChanged` fires on every
  /// keystroke — using `setState` rebuilds the entire FormBuilder tree
  /// per keystroke, which is a non-trivial cost on long forms. The
  /// notifier scopes the rebuild to a single [ValueListenableBuilder] in
  /// the AppBar `actions` list.
  final ValueNotifier<bool> _isFormDirty = ValueNotifier<bool>(false);

  /// Drives the AppBar push-to-server spinner. Held in a [ValueNotifier]
  /// for the same reason as [_isFormDirty]: a long-running push must not
  /// keep the whole form rebuilding while the spinner spins.
  final ValueNotifier<bool> _isSyncing = ValueNotifier<bool>(false);

  /// True while the form waits for a field's work (a photo still uploading)
  /// before it saves; the Save button shows a spinner and is off meanwhile.
  final ValueNotifier<bool> _waitingForFieldWork = ValueNotifier<bool>(false);

  Map<String, dynamic> get _currentDocData =>
      _savedDocData ?? widget.document?.data ?? widget.initialData ?? {};

  /// True if document is submitted (docstatus == 1). Form is read-only when submitted.
  ///
  /// Not when the server refused to create the document: it has nothing then,
  /// and the user has to be able to correct it. For a document the server
  /// already has, the queue cannot tell. A save carries `docstatus`, so one
  /// that was accepted submitted the document, even when its reply was lost and
  /// the row shows another error since. Those stay read-only.
  bool get _isSubmitted {
    final createRefused = _syncErrorRows.any(
      (r) =>
          r.operation == OutboxOperation.insert &&
          r.state == OutboxState.paused,
    );
    if (createRefused) return false;
    final d = _currentDocData['docstatus'];
    if (d == null) return false;
    if (d == 1) return true;
    if (d == '1') return true;
    return false;
  }

  static bool _formDataEquals(
    Map<String, dynamic> a,
    Map<String, dynamic> b,
    DocTypeMeta meta,
  ) {
    String norm(DocField f, dynamic v) {
      if (f.fieldtype == 'Check') {
        if (v == null) return '0';
        if (v == true) return '1';
        if (v == false) return '0';
        final s = v.toString().trim();
        if (s.isEmpty) return '0';
        return (s == '1' || s.toLowerCase() == 'true') ? '1' : '0';
      }
      return isBlankFieldValue(null, v) ? '' : v.toString().trim();
    }

    for (final f in meta.fields) {
      final k = f.fieldname;
      if (k == null || k.isEmpty || f.hidden || !f.isDataField) continue;
      final sa = norm(f, a[k]);
      final sb = norm(f, b[k]);
      if (sa != sb) return false;
    }
    return true;
  }

  void _setSaving(bool value) {
    if (mounted) {
      setState(() {
        _isSaving = value;
      });
      widget.onSaveStateChanged?.call(value);
    }
  }

  void _onFormDataChanged(Map<String, dynamic> currentData) {
    final baseline = _baselineFormData ?? _currentDocData;
    final dirty = !_formDataEquals(currentData, baseline, widget.meta);
    if (mounted) {
      _isFormDirty.value = dirty;
      widget.onFormDirtyChanged?.call(dirty);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _workflowService = widget.api != null ? WorkflowService(widget.api!) : null;
    _buildMediaResolver();
    _baselineFormData = Map<String, dynamic>.from(_currentDocData);
    _loadWorkflowTransitions();
    _loadSyncErrors();
    _loadPendingAttachmentPaths();
    widget.onFormDirtyChanged?.call(false);
    // Fire-and-forget: readiness is async, and the form must build now. The
    // barrier appears a frame later if the device cannot locate the record.
    _evaluateLocationGate();

    if (widget.mode == FormBuilderMode.reactive) {
      _formController =
          widget.controller ??
          FormController(
            meta: widget.meta,
            initialData: widget.document?.data ?? widget.initialData,
            sessionUser: widget.sessionUser,
            roundNumbersOnSave: widget.roundNumbersOnSave,
          );
      _ownsFormController = widget.controller == null;
      widget.onControllerReady?.call(_formController!);
    }
  }

  // Reactive mode: resolved controller (app-provided or FormScreen-created).
  FormController? _formController;
  bool _ownsFormController = false;

  // Enclosing route, captured in didChangeDependencies() where the element is
  // guaranteed active. App-lifecycle callbacks read this cached reference
  // instead of calling ModalRoute.of(context): `mounted` stays true during the
  // inactive phase (after deactivate(), before unmount()), so an ancestor
  // lookup there can assert "Looking up a deactivated widget's ancestor".
  ModalRoute<dynamic>? _route;

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _isFormDirty.dispose();
    _isSyncing.dispose();
    _waitingForFieldWork.dispose();
    if (_ownsFormController) _formController?.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Cache the enclosing route while the element is active so lifecycle
    // callbacks never look it up on a deactivated context.
    _route = ModalRoute.of(context);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    // Every mounted FormScreen subscribed to WidgetsBindingObserver
    // receives this callback on app resume — including off-screen
    // IndexedStack / PageView siblings that stay mounted by design.
    // Without this gate, an N-tab form host hits the outbox DAO N
    // times per foreground. Cap to the form the user is actually
    // looking at. (PR#36 round-2 M14)
    if (!mounted) return;
    // Use the route cached in didChangeDependencies — NOT ModalRoute.of(context)
    // here. `mounted` is still true while an element is inactive (deactivated
    // but not yet unmounted), and an ancestor lookup on such a context asserts
    // "Looking up a deactivated widget's ancestor is unsafe", destabilising the
    // element tree (the cascade then surfaces as `_dependents.isEmpty`).
    final route = _route;
    if (route != null && !route.isCurrent) return;
    _loadSyncErrors();
    _loadPendingAttachmentPaths();
    // The user may have granted the permission or switched location on while
    // they were away in Settings; this is the only signal that they are back.
    _evaluateLocationGate();
  }

  @override
  void didUpdateWidget(covariant FormScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    final hadEdits = _isFormDirty.value;
    final otherDocument =
        oldWidget.meta.name != widget.meta.name ||
        oldWidget.document?.localId != widget.document?.localId;
    // By value: a host may build an equal copy in every build, and that is no
    // reason to forget what the last save returned.
    final otherData =
        !ThreeWayMerge.deepEquals(
          oldWidget.document?.data,
          widget.document?.data,
        ) ||
        !ThreeWayMerge.deepEquals(oldWidget.initialData, widget.initialData);
    // The controller keeps the values of the same document while it has edits.
    final keepsEdits = _ownsFormController && hadEdits && !otherDocument;
    final shownBefore =
        _savedDocData ?? oldWidget.document?.data ?? oldWidget.initialData;
    // A host reusing this screen for "save and add another" hands over a null
    // document after a populated one. That is a NEW record, so it needs a new
    // identity — otherwise the next create carries the previous document's key
    // and resolves to it. Mirrors the realignment this screen already does on
    // the same transition for creation metadata, for the same reason.
    if (oldWidget.document != null && widget.document == null) {
      _startNewDocumentIdentity();
    }
    if (otherDocument || otherData) {
      _workflowUpdatedDocData = null;
      _savedDocData = null;
      // The next save then takes the new data where the user changed nothing,
      // instead of writing the old values over it.
      _lastSubmitted = keepsEdits ? _lastSubmitted ?? shownBefore : null;
    }
    if (otherDocument) _createdName = null;
    if (otherDocument ||
        otherData ||
        oldWidget.document?.serverId != widget.document?.serverId ||
        oldWidget.api != widget.api) {
      _workflowTransitions = null;
      _buildMediaResolver();
      _workflowService = widget.api != null
          ? WorkflowService(widget.api!)
          : null;
      _baselineFormData = Map<String, dynamic>.from(_currentDocData);
      _isFormDirty.value = keepsEdits;
      widget.onFormDirtyChanged?.call(keepsEdits);
      _loadWorkflowTransitions();
      _loadSyncErrors();
      _loadPendingAttachmentPaths();
      // Keep the creation capture aligned with which record this screen now
      // shows. A host that reuses one FormScreen element can swap either way,
      // and both directions are wrong if the capture is left alone:
      //   doc -> null ("save and add another"): the new record would get no
      //     stamps at all, because initState already ran for the edit.
      //   null -> doc (host resolves the document asynchronously): the capture
      //     from the new-record open would stamp an EXISTING record, filling a
      //     blank `mobile_created_at` on an old Desk-created row with today's
      //     date. That writes wrong data, not merely missing data.
      // `_beginCreationCaptureIfNew` is idempotent, so an unrelated rebuild in
      // the same new-record session keeps the original start time.
      if (widget.document != null) {
        _creationMeta = null;
        if (_locationBlock != null) _locationBlock = null;
      } else {
        _evaluateLocationGate();
      }
    }
    if (otherDocument && widget.document != null) {
      _createAttempts = CreateAttempts(stored: widget.document!.data);
    }
    // The controller outlives the change, so it has to take the new values, or
    // a save would write the old ones into this document. Values the user has
    // typed stay when it is still the same document. After the build, because
    // the host may rebuild when the controller changes.
    if (_ownsFormController && (otherDocument || otherData && !hadEdits)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _formController!.reset(
          meta: widget.meta,
          initialData: widget.document?.data ?? widget.initialData,
        );
      });
    }
  }

  Future<void> _loadSyncErrors() async {
    final localId = widget.document?.localId;
    if (localId == null || localId.isEmpty) {
      if (_syncErrorRows.isNotEmpty && mounted) {
        setState(() => _syncErrorRows = const []);
      }
      return;
    }
    try {
      final rows = await widget.repository.getSyncErrorsForDoc(
        doctype: widget.meta.name,
        mobileUuid: localId,
      );
      if (!mounted) return;
      setState(() => _syncErrorRows = rows);
    } catch (e, st) {
      // Banner is best-effort; a query failure should never block the
      // form from rendering.
      sdkLog('FormScreen: _loadSyncErrors failed — $e\n$st');
    }
  }

  Future<void> _loadPendingAttachmentPaths() async {
    final localId = widget.document?.localId;
    if (localId == null || localId.isEmpty) {
      if (_pendingAttachmentPaths.isNotEmpty && mounted) {
        setState(() => _pendingAttachmentPaths = const {});
      }
      return;
    }
    // Skip the DB round-trip for forms that can hold no attachment — either
    // directly (Attach/Attach Image/Image) or inside a child table. Avoids a
    // needless query (and any pending markers) on plain forms.
    final canHoldAttachment = widget.meta.fields.any((f) {
      final t = f.fieldtype;
      return t == 'Attach' ||
          t == 'Attach Image' ||
          t == 'Image' ||
          t == 'Table' ||
          t == 'Table MultiSelect';
    });
    if (!canHoldAttachment) {
      if (_pendingAttachmentPaths.isNotEmpty && mounted) {
        setState(() => _pendingAttachmentPaths = const {});
      }
      return;
    }
    try {
      final map = await widget.repository.pendingAttachmentLocalPaths(localId);
      if (!mounted) return;
      setState(() => _pendingAttachmentPaths = map);
    } catch (e, st) {
      // Preview resolution is best-effort; a lookup failure just falls back to
      // the broken-image placeholder — never blocks the form.
      sdkLog('FormScreen: _loadPendingAttachmentPaths failed — $e\n$st');
    }
  }

  Future<void> _retrySyncRow(int outboxId) async {
    final controller = widget.syncController;
    if (controller == null) return;
    try {
      await controller.retry(outboxId);
    } catch (e, st) {
      sdkLog('FormScreen: retry($outboxId) failed — $e\n$st');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              sdkTr('Retry failed: {0}', [toUserFriendlyMessage(e)]),
            ),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
    await _loadSyncErrors();
  }

  /// Drains the outbox without pulling. Upstream rows TierComputer
  /// places ahead of this record go in the same drain.
  Future<void> _handlePushRecord() async {
    final svc = widget.syncService;
    if (svc == null) return;
    _isSyncing.value = true;
    try {
      await svc.pushSync(doctype: widget.meta.name);
    } catch (e, st) {
      sdkLog('FormScreen: pushSync failed — $e\n$st');
      if (mounted) {
        showStatusSnackBar(
          context,
          'Push failed: ${toUserFriendlyMessage(e)}',
          severity: SnackBarSeverity.error,
        );
      }
      return;
    } finally {
      if (mounted) _isSyncing.value = false;
    }
    await _loadSyncErrors();
    if (!mounted) return;
    final stuck = _syncErrorRows.isNotEmpty;
    showStatusSnackBar(
      context,
      stuck ? sdkTr('Push completed with errors') : sdkTr('Pushed'),
      severity: stuck ? SnackBarSeverity.warning : SnackBarSeverity.success,
      duration: const Duration(seconds: 2),
    );
  }

  Future<void> _loadWorkflowTransitions() async {
    if (!widget.meta.hasWorkflow ||
        !widget.showWorkflowActions ||
        widget.api == null ||
        widget.document?.serverId == null) {
      return;
    }
    setState(() => _workflowLoading = true);
    try {
      final list = await _workflowService!.getTransitions(
        widget.meta.name,
        widget.document!.serverId!,
      );
      if (mounted) {
        setState(() {
          _workflowTransitions = list;
          _workflowLoading = false;
        });
      }
    } catch (e, st) {
      sdkLog('FormScreen._loadWorkflowTransitions failed — $e\n$st');
      if (mounted) {
        setState(() {
          _workflowTransitions = [];
          _workflowLoading = false;
        });
      }
    }
  }

  Future<void> _applyWorkflowAction(String action) async {
    if (widget.api == null || widget.document?.serverId == null) return;
    final doctype = widget.meta.name;
    final document = widget.document!;
    final serverName = document.serverId!;
    try {
      final updated = await _workflowService!.applyWorkflow(
        doctype,
        serverName,
        action,
      );
      if (updated['doctype'] != doctype ||
          updated['name']?.toString() != serverName) {
        if (mounted) {
          showStatusSnackBar(
            context,
            sdkTr(
              'The server did not return the updated document. '
              'Sync to see its current state.',
            ),
            severity: SnackBarSeverity.error,
          );
        }
        return;
      }
      final local = await widget.repository.getRowFromPerDoctypeTable(
        doctype,
        serverName,
      );
      if (local == null || local['sync_status'] == 'synced') {
        // The server has saved it already. Sent again, it would run the save
        // hooks twice, and a cancelled document would be refused.
        // Online mode only keeps a copy up to date that is already there.
        if (local != null || widget.repository.offlineMode.enabled) {
          await _storeCopy(
            () => widget.repository.applyServerDocument(
              doctype: doctype,
              serverName: serverName,
              data: updated,
            ),
          );
        }
      } else {
        // An edit is still waiting on the device. The server's copy replaces it
        // and goes out in its place.
        await widget.repository.saveDocument(
          doctype: doctype,
          data: {...updated, 'mobile_uuid': document.localId},
        );
      }
      if (mounted && widget.document?.localId == document.localId) {
        setState(() {
          _workflowUpdatedDocData = updated;
          _savedDocData = updated;
          _lastSubmitted = null;
          _baselineFormData = Map<String, dynamic>.from(updated);
        });
        // Without it, the next save would send back the values and the state
        // from before the action.
        _formController?.reset(initialData: updated);
        _isFormDirty.value = false;
        await _loadWorkflowTransitions();
        if (mounted) {
          showStatusSnackBar(
            context,
            'Workflow: $action',
            severity: SnackBarSeverity.success,
          );
        }
      }
    } catch (e, st) {
      sdkLog('FormScreen._applyWorkflowAction($action) failed — $e\n$st');
      if (mounted) {
        showStatusSnackBar(
          context,
          toUserFriendlyMessage(e),
          severity: SnackBarSeverity.error,
        );
      }
    }
  }

  Future<void> _showWorkflowActionsSheet() async {
    if (_workflowLoading) {
      return;
    }
    final stateField = widget.meta.workflowStateField;
    final currentState = stateField != null
        ? _currentDocData[stateField]?.toString()
        : null;

    await showModalBottomSheet<void>(
      context: context,
      builder: (context) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ListTile(
                title: Text(
                  widget.translate != null
                      ? widget.translate!('Current State')
                      : 'Current State',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  currentState?.isNotEmpty == true ? currentState! : '—',
                ),
              ),
              const Divider(height: 1),
              if (_workflowTransitions == null || _workflowTransitions!.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  child: Text(
                    widget.translate != null
                        ? widget.translate!(
                            'No workflow actions available for this state.',
                          )
                        : sdkTr(
                            'No workflow actions available for this state.',
                          ),
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                )
              else
                ..._workflowTransitions!.map((t) {
                  return ListTile(
                    title: Text(t.action),
                    onTap: () {
                      Navigator.pop(context);
                      _applyWorkflowAction(t.action);
                    },
                  );
                }),
            ],
          ),
        );
      },
    );
  }

  Future<void> _handleButtonPressed(
    DocField field,
    Map<String, dynamic> formData,
  ) async {
    final method = field.options?.trim();
    if (method == null || method.isEmpty) {
      if (mounted) {
        showStatusSnackBar(
          context,
          sdkTr(
            '{0}: Action not configured for mobile. This button may use client-side logic only available on web.',
            [field.displayLabel],
          ),
          severity: SnackBarSeverity.warning,
        );
      }
      return;
    }

    if (widget.api == null) {
      if (mounted) {
        showStatusSnackBar(
          context,
          sdkTr('Action unavailable offline'),
          severity: SnackBarSeverity.warning,
        );
      }
      return;
    }

    try {
      await widget.api!.call(method, args: {'doc': formData});
      if (mounted) {
        showStatusSnackBar(
          context,
          sdkTr('Action completed'),
          severity: SnackBarSeverity.success,
        );
      }
    } catch (e, st) {
      sdkLog('FormScreen.action($method) failed — $e\n$st');
      if (mounted) {
        showStatusSnackBar(
          context,
          toUserFriendlyMessage(e),
          severity: SnackBarSeverity.error,
        );
      }
    }
  }

  Future<Map<String, dynamic>?> _fetchLinkedDocument(
    String linkedDoctype,
    String docName,
  ) async {
    // Per-doctype table covers both synced (server_name) and offline-only
    // (mobile_uuid) rows without touching the legacy documents table.
    try {
      final row = await widget.repository.getRowFromPerDoctypeTable(
        linkedDoctype,
        docName,
      );
      if (row != null) return row;
    } catch (e, st) {
      sdkLog(
        'FormScreen: getRowFromPerDoctypeTable($linkedDoctype, $docName) '
        'failed — $e\n$st',
      );
    }
    // If the value is shaped like a mobile_uuid, it is a local identity
    // and must never be looked up on the server — Frappe naming series
    // never produce v4 UUIDs, so `getByName(..., uuid)` is guaranteed
    // to 500. This guards against orphan-link cases (the linked local
    // row was deleted/replaced after sync, or the `<field>__is_local`
    // flag was never set) by failing closed instead of leaking the
    // mobile_uuid out of the device.
    if (looksLikeMobileUuid(docName)) return null;
    if (widget.api != null) {
      try {
        return await widget.api!.doctype.getByName(linkedDoctype, docName);
      } catch (e, st) {
        sdkLog(
          'FormScreen: api.doctype.getByName($linkedDoctype, $docName) '
          'failed — $e\n$st',
        );
      }
    }
    return null;
  }

  /// Starts creation capture for a brand-new record. A no-op for an edit — an
  /// existing record was already stamped when it was first created.
  ///
  /// Runs at form open rather than at save so `mobile_created_at` records when
  /// the user *started* the record; stamping at save would make it a duplicate
  /// of Frappe's own `creation`. The location read is not awaited: it needs a
  /// permission grant and a fix, and the form must be usable immediately.
  void _beginCreationCaptureIfNew() {
    if (!_creationCaptureApplies) return;
    if (_creationMeta != null) return;
    _creationMeta = _capture.begin();
  }

  /// True when this screen should capture creation metadata at all: a NEW
  /// record, on a DocType that declares the fields.
  ///
  /// The DocType gate is what keeps every other form untouched. Without it,
  /// opening ANY new-record form would demand location — and block on it —
  /// even though the doctype has nowhere to store the result, which is every
  /// doctype on a server without `mobile_control`.
  bool get _creationCaptureApplies =>
      widget.document == null && declaresCreationMeta(widget.meta);

  /// Re-reads device readiness and either clears the block and starts the
  /// capture, or raises the barrier.
  ///
  /// The capture is started only once the device is actually capable of a fix.
  /// Starting it earlier would burn the read against a denied permission and
  /// then save an empty location even after the user granted it — which is the
  /// whole failure this gate exists to prevent.
  Future<void> _evaluateLocationGate() async {
    if (!_creationCaptureApplies) return;
    final readiness = await _capture.readiness();
    if (!mounted) return;
    if (isLocationReady(readiness)) {
      if (_locationBlock != null) setState(() => _locationBlock = null);
      _beginCreationCaptureIfNew();
      return;
    }
    // A known-blocked permission is sticky until it actually becomes ready.
    // Same Android 8 quirk as in [_requestLocationPermission]: a plain check
    // reports `denied` even when the OS has stopped asking, so letting a check
    // overwrite `permissionBlocked` would demote the barrier back to an
    // "Allow location" button that cannot work.
    if (_locationBlock == LocationReadiness.permissionBlocked &&
        readiness == LocationReadiness.permissionDenied) {
      return;
    }
    setState(() => _locationBlock = readiness);
  }

  /// Barrier action for an askable denial: show the OS dialog, then apply what
  /// the REQUEST reported.
  ///
  /// The request's own result is used rather than a fresh `checkPermission()`,
  /// and that is load-bearing rather than a shortcut. Verified on an Android 8
  /// device: after "Don't ask again" the permission flags are `USER_FIXED` and
  /// the OS never prompts again, yet `checkPermission()` still answers plain
  /// `denied` — only the request comes back `deniedForever`. Re-deriving
  /// readiness from a check therefore lost the one fact worth knowing and left
  /// the barrier looping on "Allow location", a button the OS had already
  /// decided to ignore.
  Future<void> _requestLocationPermission() async {
    setState(() => _locationBusy = true);
    LocationReadiness result;
    try {
      result = await _capture.requestPermission();
    } finally {
      if (mounted) setState(() => _locationBusy = false);
    }
    if (!mounted) return;
    if (isLocationReady(result)) {
      setState(() => _locationBlock = null);
      _beginCreationCaptureIfNew();
      return;
    }
    setState(() => _locationBlock = result);
  }

  /// Barrier action for a blocked permission / disabled service. Nothing is
  /// awaited beyond the hop itself — the user changes the setting outside the
  /// app, and `didChangeAppLifecycleState` re-evaluates when they come back.
  Future<void> _openLocationSettings({required bool appSettings}) async {
    setState(() => _locationBusy = true);
    try {
      if (appSettings) {
        await openLocationAppSettings();
      } else {
        await openDeviceLocationSettings();
      }
    } finally {
      if (mounted) setState(() => _locationBusy = false);
    }
  }

  /// Merges the creation stamps into [payload]. Waits briefly for a location
  /// read that has not landed yet — see [kCreationLocationSaveWait] for why the
  /// wait is short. No-op when this is an edit, when the doctype does not
  /// declare the fields, or when the payload already carries values.
  Future<Map<String, dynamic>> _withCreationMeta(
    Map<String, dynamic> payload,
  ) async {
    final meta = _creationMeta;
    if (meta == null) return payload;
    return stampCreationMeta(
      meta: widget.meta,
      data: payload,
      createdAt: formatFrappeDatetime(meta.startedAt),
      latitudeLongitude: await meta.location(),
    );
  }

  /// Creates the document from [payload] and returns it as the server has it.
  ///
  /// When an earlier try has created it already, its reply was lost: the server
  /// has what was sent then, and gets what the user has changed since.
  Future<Map<String, dynamic>> _createOnServer(
    Map<String, dynamic> payload, {
    required DocTypeMeta meta,
    required CreateAttempts attempts,
  }) async {
    final service = widget.api!.document;
    final Map<String, dynamic> result;
    try {
      result = await service.createDocument(meta.name, payload);
    } catch (_) {
      attempts.add(payload);
      rethrow;
    }
    final edits = isResolvedExisting(result)
        ? attempts.editsOf(payload, existing: result, meta: meta)
        : const <String, Object?>{};
    attempts.add(payload);
    if (edits.isEmpty) return result;
    final modified = result['modified'];
    final updated = await service.updateDocument(
      meta.name,
      result['name'].toString(),
      // `modified`: refused when someone changes the document in between.
      {...edits, 'modified': ?modified},
    );
    return {...result, ...updated};
  }

  /// Submits [saved], a document of the server, when its DocType is submittable
  /// and it is still a draft: this screen keeps no drafts of those. Returns the
  /// document as it is afterwards.
  Future<Map<String, dynamic>> _submitIfDraft(
    DocTypeMeta meta,
    Map<String, dynamic> saved,
  ) async {
    if (!meta.isSubmittable) return saved;
    if ((int.tryParse('${saved['docstatus'] ?? 0}') ?? 0) != 0) return saved;
    final submitted = await widget.api!.document.submitDocument(
      meta.name,
      saved['name'].toString(),
    );
    return {...saved, ...submitted, 'docstatus': 1};
  }

  /// Stores the device's copy of what the server has just saved. When that
  /// fails, the save has still succeeded, and an error would make the user save
  /// again.
  Future<void> _storeCopy(Future<void> Function() store) async {
    try {
      await store();
    } catch (e, st) {
      sdkLog('FormScreen.save: the local copy was not stored — $e\n$st');
    }
  }

  Future<void> _handleSubmit(Map<String, dynamic> formData) async {
    // The fields are locked meanwhile, so a second Save has nothing to add.
    if (_isSaving) return;
    // Read before the first wait: the host can show another document before the
    // server answers, and nothing of this one may end up in that one.
    final meta = widget.meta;
    final document = widget.document;
    final mobileUuid = _documentMobileUuid;
    final savedName = _serverName;
    final current = _currentDocData;
    final lastSubmitted = _lastSubmitted;
    final attempts = _createAttempts;
    // The document as the user leaves it: what they changed over what it is now.
    Map<String, dynamic> withChanges(Map<String, dynamic> values) {
      if (lastSubmitted == null) return {...current, ...values};
      // The form holds a blank for a field that never had a value. That is no
      // change.
      final ours = {...values};
      dropBlanksNotLoaded(ours, loaded: lastSubmitted, meta: meta);
      return {
        ...values,
        ...current,
        ...ThreeWayMerge.mergeFields(
          base: lastSubmitted,
          ours: ours,
          theirs: current,
        ),
      };
    }

    bool stillShown() =>
        widget.meta.name == meta.name &&
        widget.document?.localId == document?.localId;
    // Local-first validation: DB-independent rules run on-device so the user
    // sees errors at save-time rather than at sync-time. Returns null on pass;
    // a non-null String aborts the save and is shown to the user.
    if (widget.validator != null) {
      final error = widget.validator!(formData);
      if (error != null) {
        setState(() {
          _errorMessage = error;
        });
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(error),
              backgroundColor: Theme.of(context).colorScheme.error,
              behavior: SnackBarBehavior.floating,
              duration: const Duration(seconds: 5),
            ),
          );
        }
        return;
      }
    }

    // Normalize multi-select: Frappe expects comma-separated string for plain
    // multi-select fields, but Table / Table MultiSelect fields must remain as
    // List<Map> so Frappe can create child-table rows.
    var payload = Map<String, dynamic>.from(formData);
    for (final f in meta.fields) {
      final name = f.fieldname;
      if (f.allowMultiple && name != null && payload[name] is List) {
        final ft = f.fieldtype;
        if (ft == 'Table' || ft == 'Table MultiSelect') continue;
        payload[name] = (payload[name] as List)
            .map((e) => e.toString())
            .join(',');
      }
    }

    _setSaving(true);
    setState(() {
      _errorMessage = null;
    });

    // Stamp the mobile creation metadata captured when this record was
    // started. Deliberately AFTER _setSaving(true): this may wait briefly on a
    // GPS fix, and the user should see the saving indicator while it does.
    // Deliberately BEFORE the four save branches below (server-first
    // insert/update, offline insert/update), each of which reads `payload`.
    // Deliberately AFTER `widget.validator`, so a host validator never has to
    // know about system metadata it did not put there.
    payload = await _withCreationMeta(payload);
    if (!mounted) {
      _setSaving(false);
      return;
    }

    // Offline-first contract: every save queues to docs__ + outbox;
    // push is driven by the cloud icon / Sync. Server-first below
    // runs only in legacy online-only mode where there is no outbox: the save
    // reaches the server or fails. `SyncService.isOnline` cannot tell which, it
    // is false whenever offline mode is off.
    final serverFirst =
        !widget.repository.offlineMode.enabled && widget.api != null;
    // The table for a copy would make the next start clean up after offline
    // mode.
    final keepsCopy = !_savedByName;
    // The same screens leave a draft. Both are read before the first wait,
    // because offline mode can be switched on meanwhile.
    final submits = keepsCopy;

    try {
      if (serverFirst) {
        // Server-first: create/update on server, then update local.
        // Treat an offline-only document (document!=null but serverId==null)
        // the same as a brand-new doc — the server has never seen it, so we
        // must INSERT, not UPDATE. Forwarding `mobile_uuid` lets Frappe's
        // L2 idempotency match the row when push-back lands.
        final isInsert = savedName == null;
        // True when this save edits a previously-saved offline record
        // (lineage already exists locally with mobile_uuid = localId).
        // Drives both the identity-locking below and the post-save
        // reconcileServerSave path that collapses any failed outbox
        // rows for this same lineage.
        final isEditingExistingDoc = document != null;
        // Hoisted so the post-save block below can tell a create that returned
        // a usable name from one that did not. See the re-mint guard there.
        String? createdServerName;
        if (isInsert) {
          // Preserve any existing offline data + mobile_uuid from the local doc.
          if (document != null) {
            payload = {...document.data, ...payload};
          }
          // Identity is decided HERE, not by the form payload, and the same way
          // for a new document as for an edit-save: an existing record is
          // locked to its `localId` (system-owned metadata — letting a payload
          // override it forks lineage, stranding the original docs__ row and
          // its outbox entry; see `reconcileServerSave` for the companion
          // cleanup), and a new one carries this screen's own document uuid,
          // which is stable across every retry the operator makes.
          //
          // Written unconditionally so a stray null or empty string in the
          // payload cannot survive: `mobile_uuid = ''` is worse than absent,
          // because MariaDB permits many NULLs in a unique index but only one
          // empty string.
          payload['mobile_uuid'] = mobileUuid;
          final result = await _createOnServer(
            payload,
            meta: meta,
            attempts: attempts,
          );
          final serverName =
              result['name']?.toString() ?? result['docname']?.toString();
          createdServerName = serverName;
          if (serverName != null) {
            var merged = {
              ...payload,
              'docstatus': 0,
              ...result,
              'name': serverName,
            };
            if (submits) merged = await _submitIfDraft(meta, merged);
            if (isEditingExistingDoc) {
              // Collapses lineage: attach server_name to the existing
              // docs__ row, drop the failed outbox row, then apply
              // the server snapshot. Without this, the failed outbox
              // row + dirty docs__ row from the prior failed attempt
              // would stay behind alongside the freshly-synced row.
              if (keepsCopy) {
                await _storeCopy(
                  () => widget.repository.reconcileServerSave(
                    doctype: meta.name,
                    mobileUuid: document.localId,
                    serverName: serverName,
                    serverData: merged,
                  ),
                );
              }
              if (stillShown()) {
                nameSavedRows(payload, saved: merged, meta: meta);
                _createdName = serverName;
                _savedDocData = merged;
                _lastSubmitted = copyOfValues(payload);
              }
            } else if (keepsCopy) {
              await _storeCopy(
                () => widget.repository.applyServerDocument(
                  doctype: meta.name,
                  serverName: serverName,
                  data: merged,
                ),
              );
            }
          }
        } else {
          final outgoing = withChanges(payload);
          final existingData = {...outgoing};
          dropBlanksNotLoaded(outgoing, loaded: current, meta: meta);
          if (meta.isTree) {
            outgoing.removeWhere((k, _) => nestedSetFieldNames.contains(k));
          }
          final updated = await widget.api!.document.updateDocument(
            meta.name,
            savedName,
            outgoing,
          );
          var saved = {...existingData, ...updated, 'name': savedName};
          // Before the submit: when that is refused, the update stands.
          if (stillShown()) {
            nameSavedRows(payload, saved: saved, meta: meta);
            _savedDocData = saved;
            _lastSubmitted = copyOfValues(payload);
          }
          if (submits) saved = await _submitIfDraft(meta, saved);
          if (stillShown()) _savedDocData = saved;
          if (keepsCopy) {
            await _storeCopy(
              () => widget.repository.applyServerDocument(
                doctype: meta.name,
                serverName: savedName,
                data: saved,
              ),
            );
          }
        }
        if (mounted) {
          if (stillShown()) {
            setState(() {
              _baselineFormData = {..._currentDocData, ...payload};
            });
          }
          // The created document is finished; the screen is not. See
          // [_startNewDocumentIdentity].
          //
          // `serverName != null` is load-bearing. This block is reached on both
          // paths, and when the create came back with no usable name the POST
          // may still have committed — the ambiguous case. Re-minting there
          // would make a retry write a SECOND document instead of resolving to
          // the first, so the identity is kept: of the two wrong answers, the
          // one that can still be reconciled by `mobile_uuid` is the safer.
          if (document == null && createdServerName != null) {
            _startNewDocumentIdentity();
          }
          if (stillShown()) _isFormDirty.value = false;
          showStatusSnackBar(
            context,
            sdkTr('Saved successfully'),
            severity: SnackBarSeverity.success,
          );
          widget.onSaveSuccess?.call();
        }
        return;
      }

      // Offline / store-then-sync path
      if (document == null) {
        // Same document identity the online branch uses — see
        // [_newDocumentMobileUuid]. `saveDocument` mints one itself when the
        // payload carries none, so this is not load-bearing for a first save;
        // it is here so a record that starts offline and a record that starts
        // online are identified the same way, and so a retry after a failed
        // offline save reuses the identity rather than forking a second row.
        payload['mobile_uuid'] = mobileUuid;
        await widget.repository.saveDocument(doctype: meta.name, data: payload);
      } else {
        final saved = {
          ...withChanges(payload),
          'mobile_uuid': document.localId,
        };
        await widget.repository.saveDocument(doctype: meta.name, data: saved);
        if (stillShown()) {
          _savedDocData = saved;
          _lastSubmitted = copyOfValues(payload);
        }
      }

      if (mounted) {
        if (stillShown()) {
          setState(() {
            _baselineFormData = {if (document != null) ...current, ...payload};
          });
          _isFormDirty.value = false;
        }
        // Same reason as the online branch — and load-bearing here too, since
        // offline the uuid IS the local row's primary key, so reusing it writes
        // the next record over the one just saved.
        if (document == null) _startNewDocumentIdentity();
        // A save may have queued freshly-picked attachments; refresh the
        // id→local-path map so any `pending:<id>` markers resolve in-place.
        _loadPendingAttachmentPaths();
        showStatusSnackBar(
          context,
          sdkTr('Document saved successfully'),
          severity: SnackBarSeverity.success,
        );
        widget.onSaveSuccess?.call();
      }
    } catch (e, st) {
      sdkLog('FormScreen.save (server-first/offline) failed — $e\n$st');
      if (mounted) {
        setState(() {
          _errorMessage = e is FrappeException
              ? e.message
              : toUserFriendlyMessage(e);
        });
      }
    } finally {
      _setSaving(false);
      // Either branch above may have queued a fresh outbox row or
      // resolved an existing one; refresh the persistent banner.
      _loadSyncErrors();
    }
  }

  Future<void> _handleDelete() async {
    if (widget.document == null) return;

    final confirmed = await showConfirmDialog(
      context,
      title: sdkTr('Delete Document'),
      content: sdkTr('Are you sure you want to delete this document?'),
      confirmLabel: sdkTr('Delete'),
      confirmColor: Colors.red,
    );

    if (confirmed != true) return;

    _setSaving(true);

    try {
      final offlineEnabled = widget.repository.offlineMode.enabled;
      final serverName = _serverName;
      if (!offlineEnabled && widget.api != null && serverName != null) {
        await widget.api!.document.deleteDocument(widget.meta.name, serverName);
        // The server doc is gone; drop the local docs__ mirror too, else it
        // reappears in list screens until the next pull (PR#36 round-4 B5).
        await widget.repository.hardDeleteLocalMirror(
          doctype: widget.meta.name,
          mobileUuid: widget.document!.localId,
        );
      } else {
        await widget.repository.deleteDocument(
          doctype: widget.meta.name,
          mobileUuid: widget.document!.localId,
        );
      }

      if (mounted) {
        showStatusSnackBar(
          context,
          sdkTr('Document deleted'),
          severity: SnackBarSeverity.warning,
        );
        // Notify the parent BEFORE popping so the callback runs while this
        // screen is still mounted — a setState/context use inside it would
        // otherwise operate on a defunct element (M8).
        widget.onSaveSuccess?.call();
        Navigator.pop(context);
      }
    } catch (e, st) {
      sdkLog('FormScreen.delete failed — $e\n$st');
      if (mounted) {
        setState(() {
          _errorMessage = e is FrappeException
              ? e.message
              : toUserFriendlyMessage(e);
        });
      }
    } finally {
      _setSaving(false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final allowSave = (widget.canSave ?? true) && !widget.readOnly;
    final allowDelete =
        (widget.canDelete ?? (widget.document != null)) &&
        !widget.readOnly &&
        widget.document != null &&
        !_isSubmitted;

    // `_isFormDirty` and `_isSyncing` are ValueNotifiers, not setState
    // fields — so the heavy FormBuilder tree below does NOT rebuild on
    // every keystroke or while the push spinner is spinning. Only the
    // ValueListenableBuilder closures here re-run. Remaining setState
    // sites in this file (workflow loading, sync-error rows banner,
    // saving spinner) still cause full rebuilds and are tracked as
    // follow-up isolation work.

    final effectiveReadOnly = _isSaving || widget.readOnly || _isSubmitted;

    return Scaffold(
      bottomNavigationBar: widget.bottomNavigationBar,
      appBar: AppBar(
        backgroundColor: widget.screenStyle?.appBarBackgroundColor,
        title: Text(
          widget.translate != null
              ? widget.translate!(widget.meta.label ?? widget.meta.name)
              : (widget.meta.label ?? widget.meta.name),
        ),
        actions: [
          ValueListenableBuilder<bool>(
            valueListenable: _isFormDirty,
            builder: (context, dirty, _) {
              final showSave = allowSave && (dirty || widget.document == null);
              if (!showSave || widget.hideAppBarActions) {
                return const SizedBox.shrink();
              }
              return ValueListenableBuilder<bool>(
                valueListenable: _waitingForFieldWork,
                builder: (context, waiting, _) {
                  // Waiting for a photo still uploading looks like saving: the
                  // tap was taken, and a second one would do nothing.
                  final busy = _isSaving || waiting;
                  return TextButton.icon(
                    key: const Key('form_save_button'),
                    style: widget.screenStyle?.saveButtonStyle,
                    onPressed: busy ? null : () => _triggerSubmit?.call(),
                    icon: busy
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.save),
                    label: Text(sdkTr('Save')),
                  );
                },
              );
            },
          ),
          if (widget.repository.offlineMode.enabled &&
              widget.syncService != null &&
              !widget.readOnly &&
              !widget.hideAppBarActions)
            ValueListenableBuilder<bool>(
              valueListenable: _isSyncing,
              builder: (context, syncing, _) {
                return IconButton(
                  key: const Key('form_push_button'),
                  icon: syncing
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.cloud_upload),
                  onPressed: syncing || _isSaving ? null : _handlePushRecord,
                  tooltip: sdkTr('Push to server'),
                );
              },
            ),
          if (allowDelete && !widget.hideAppBarActions)
            IconButton(
              icon: Icon(
                Icons.delete,
                color: widget.screenStyle?.deleteIconColor,
              ),
              onPressed: _isSaving ? null : _handleDelete,
              tooltip: sdkTr('Delete'),
            ),
        ],
      ),
      body: Stack(
        children: [
          // Disabled — not merely covered — while the location gate blocks a
          // new record, so nothing behind the barrier can be typed into even
          // if a gesture reached it.
          AbsorbPointer(
            key: const Key('form_location_absorber'),
            absorbing: _locationBlock != null,
            child: Column(
              children: [
                if (_syncErrorRows.isNotEmpty)
                  SyncErrorBanner(
                    rows: _syncErrorRows,
                    onRetry: widget.syncController == null
                        ? null
                        : _retrySyncRow,
                  ),
                if (_errorMessage != null)
                  ErrorMessageBanner(message: _errorMessage!),
                if (widget.meta.hasWorkflow &&
                    widget.document != null &&
                    widget.api != null)
                  _WorkflowHeader(
                    meta: widget.meta,
                    documentData: _currentDocData,
                    loading: _workflowLoading,
                    translate: widget.translate,
                    onShowActions: _showWorkflowActionsSheet,
                    showActions: widget.showWorkflowActions,
                  ),
                Expanded(
                  // Lets the Save button show that the form is waiting for a
                  // photo still uploading before it saves.
                  child: FieldWorkWaitScope(
                    waiting: _waitingForFieldWork,
                    child: FrappeFormBuilder(
                      key: widget.document != null
                          ? ValueKey('form_${widget.document!.localId}')
                          : const ValueKey('form_new'),
                      mode: widget.mode,
                      controller: _formController,
                      meta: widget.meta,
                      initialData:
                          _workflowUpdatedDocData ??
                          widget.document?.data ??
                          widget.initialData,
                      onSubmit: _handleSubmit,
                      readOnly: effectiveReadOnly,
                      onFormDataChanged: _onFormDataChanged,
                      linkOptionService: widget.linkOptionService,
                      useLinkFieldCoordinator: widget.useLinkFieldCoordinator,
                      customFieldFactory: widget.customFieldFactory,
                      uploadFile: widget.api != null
                          ? (file) async {
                              final res = await widget.api!.attachment
                                  .uploadFile(file);
                              return res['file_url'] as String? ??
                                  res['file_name'] as String?;
                            }
                          : null,
                      fileUrlBase: widget.api?.baseUrl,
                      imageHeaders: widget.api?.requestHeaders,
                      isOnline: widget.isOnline,
                      pendingAttachmentPaths: _pendingAttachmentPaths,
                      mediaResolver: _mediaResolver?.resolve,
                      // Queue-aware: refuses to delete a staged file a
                      // `pending_attachments` row still owns. See
                      // `OfflineRepository.reclaimDiscardedAttachment`.
                      reclaimAttachment:
                          widget.repository.reclaimDiscardedAttachment,
                      // Read live through the repository so a mid-session toggle
                      // flip takes effect on the next pick.
                      isOfflineMode: () =>
                          widget.repository.offlineMode.enabled,
                      imagePickSource: widget.imagePickSource,
                      fetchLinkedDocument: _fetchLinkedDocument,
                      getMeta: widget.metaService != null
                          ? (doctype) => widget.metaService!.getMeta(doctype)
                          : null,
                      creationCapture: _capture,
                      sessionUser: widget.sessionUser,
                      roundNumbersOnSave: widget.roundNumbersOnSave,
                      registerSubmit: (trigger) {
                        _triggerSubmit = trigger;
                        widget.registerSubmit?.call(trigger);
                      },
                      onButtonPressed: widget.onButtonPressed != null
                          ? (field, formData) => widget.onButtonPressed!(
                              field,
                              formData,
                              _handleButtonPressed,
                            )
                          : _handleButtonPressed,
                      style: widget.style,
                      translate: widget.translate,
                      onFieldChange: widget.onFieldChange,
                      getLinkFilterBuilder: widget.getLinkFilterBuilder,
                      cascadeProgrammaticChanges:
                          widget.cascadeProgrammaticChanges,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (_isSaving)
            Positioned.fill(
              child: IgnorePointer(
                child: Container(
                  color: Colors.black26,
                  child: Center(
                    child: Card(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const SizedBox(
                              width: 40,
                              height: 40,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                            const SizedBox(height: 16),
                            Text(
                              sdkTr('Saving...'),
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          // Last child so it covers the form, the banners and the saving
          // overlay alike: while the device cannot locate a new record, none of
          // it may be interacted with. `Back` still pops the route.
          if (_locationBlock != null)
            LocationRequiredBarrier(
              readiness: _locationBlock!,
              busy: _locationBusy,
              onGrant: _requestLocationPermission,
              onOpenAppSettings: () => _openLocationSettings(appSettings: true),
              onOpenLocationSettings: () =>
                  _openLocationSettings(appSettings: false),
              onRecheck: _evaluateLocationGate,
            ),
        ],
      ),
    );
  }
}

class _WorkflowHeader extends StatelessWidget {
  const _WorkflowHeader({
    required this.meta,
    required this.documentData,
    required this.loading,
    this.translate,
    required this.onShowActions,
    required this.showActions,
  });

  final DocTypeMeta meta;
  final Map<String, dynamic> documentData;
  final bool loading;
  final String Function(String)? translate;
  final VoidCallback onShowActions;
  final bool showActions;

  @override
  Widget build(BuildContext context) {
    final stateField = meta.workflowStateField;
    final currentState = stateField != null
        ? documentData[stateField]?.toString()
        : null;
    final stateLabel = currentState?.isNotEmpty == true ? currentState! : '—';

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.blue.shade50,
        border: Border(bottom: BorderSide(color: Colors.blue.shade200)),
      ),
      child: Row(
        children: [
          Text(
            translate != null ? translate!('Status') : 'Status',
            style: TextStyle(
              fontWeight: FontWeight.w600,
              color: Colors.blue.shade900,
            ),
          ),
          const SizedBox(width: 8),
          Chip(
            label: Text(
              stateLabel,
              style: TextStyle(fontSize: 12, color: Colors.blue.shade900),
            ),
            backgroundColor: Colors.blue.shade100,
          ),
          const Spacer(),
          if (loading)
            const SizedBox(
              height: 20,
              width: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          else if (showActions)
            TextButton.icon(
              onPressed: onShowActions,
              icon: const Icon(Icons.playlist_play),
              label: Text(
                translate != null ? translate!('Actions') : 'Actions',
              ),
            ),
        ],
      ),
    );
  }
}
