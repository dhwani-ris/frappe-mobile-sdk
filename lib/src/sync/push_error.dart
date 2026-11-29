import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../api/exceptions.dart';
import '../models/outbox_row.dart';

/// Common base for every error the push pipeline can raise. Each maps to
/// an [ErrorCode] so the engine can branch on it and write the right
/// state into the outbox row.
abstract class PushError implements Exception {
  String get message;
  ErrorCode toErrorCode();
}

class NetworkError extends PushError {
  @override
  final String message;
  NetworkError({required this.message});
  @override
  ErrorCode toErrorCode() => ErrorCode.NETWORK;
  @override
  String toString() => 'NetworkError: $message';
}

class TimeoutError extends PushError {
  @override
  final String message;
  TimeoutError({required this.message});
  @override
  ErrorCode toErrorCode() => ErrorCode.TIMEOUT;
  @override
  String toString() => 'TimeoutError: $message';
}

/// The server rejected the request with a 401 — the device's session
/// expired mid-push. Session-expiry class: transient and auto-retryable
/// once the token refresh (Fix A) restores the bearer.
class AuthError extends PushError {
  @override
  final String message;
  AuthError({required this.message});
  @override
  ErrorCode toErrorCode() => ErrorCode.AUTH;
  @override
  String toString() => 'AuthError: $message';
}

/// Frappe `check_if_latest` failed — the row has been modified on the
/// server since our snapshot. Engine catches this and triggers a
/// three-way merge + retry-once cycle.
class TimestampMismatchError extends PushError {
  final String? serverModified;
  TimestampMismatchError({this.serverModified});
  @override
  String get message =>
      'Server document was modified '
      '(server_modified=${serverModified ?? "unknown"})';
  @override
  ErrorCode toErrorCode() => ErrorCode.TIMESTAMP_MISMATCH;
}

/// A delete request hit a row that's still linked to others. The engine
/// surfaces this to the UI so the user can choose `Delete all` (cascade)
/// or `Fix manually`.
class LinkExistsError extends PushError {
  /// Doctype → list of server names blocking this delete.
  final Map<String, List<String>> linked;
  LinkExistsError({required this.linked});

  @override
  String get message {
    final parts = linked.entries
        .map((e) => '${e.key}×${e.value.length}')
        .join(', ');
    return 'LinkExists: $parts';
  }

  @override
  ErrorCode toErrorCode() => ErrorCode.LINK_EXISTS;

  String asJsonString() => jsonEncode({'linked': linked});
}

/// Cannot proceed: a Link target hasn't been synced yet, or an attachment
/// upload failed terminally. Engine flips the outbox row to `blocked`.
/// Retries when upstream becomes available (e.g., after the parent's
/// own INSERT lands).
///
/// [reason] is an optional human-readable detail (e.g. the underlying HTTP
/// error from a failed attachment upload) — surfaced in [message] so it
/// reaches `SyncErrorsScreen` without the user having to dig into the
/// `pending_attachments` table.
class BlockedByUpstream extends PushError {
  final String field;
  final String targetDoctype;
  final String targetUuid;
  final String? reason;
  BlockedByUpstream({
    required this.field,
    required this.targetDoctype,
    required this.targetUuid,
    this.reason,
  });
  @override
  String get message {
    final base =
        'BlockedByUpstream field=$field target=$targetDoctype/$targetUuid';
    if (reason == null || reason!.isEmpty) return base;
    return '$base — $reason';
  }

  @override
  ErrorCode toErrorCode() => ErrorCode.UNKNOWN;
}

/// Server already has a row with our `mobile_uuid`. The push engine
/// catches this on INSERT and recovers by fetching the existing doc and
/// writing back as if the original POST had succeeded — Spec §5.7
/// L1 (autoname=field:mobile_uuid) and L2 (consumer's `before_insert`
/// hook) paths both surface here.
///
/// L2's hook raises `frappe.DuplicateEntryError(doctype, existing)` so
/// the consumer's HTTP layer should populate [existingName] when it
/// constructs this error. L1 leaves it null because `name == mobile_uuid`
/// is implicit.
class DuplicateEntryError extends PushError {
  final String? existingName;

  /// True when the server named the `mobile_uuid` key: the record really is
  /// already there, and if it cannot be linked a re-send hits the same
  /// refusal. False for any other clash (a naming-series `name` collision on
  /// a sequential series, for one), where nothing committed and a retry can
  /// succeed, so the engine keeps it in the transient budget (SPEC-0030 v1.1
  /// M3). Defaults to false: an unattributed duplicate is not assumed final.
  final bool namesMobileUuid;

  DuplicateEntryError({this.existingName, this.namesMobileUuid = false});
  @override
  String get message =>
      'DuplicateEntryError'
      '${existingName != null ? ' existing=$existingName' : ''}';
  @override
  ErrorCode toErrorCode() => ErrorCode.UNKNOWN;
  @override
  String toString() => message;
}

/// A push succeeded (or was adopted) as server row [serverName], but another
/// local row already holds that `server_name` AND has unsent edits of its
/// own, so the two cannot be folded together automatically. Raised by
/// `ResponseWriteback`; the engine marks the outbox row `conflict`.
/// SPEC-0030 v1.1 H1.
class LocalServerNameClash extends PushError {
  final String serverName;
  final String otherMobileUuid;
  LocalServerNameClash({
    required this.serverName,
    required this.otherMobileUuid,
  });
  @override
  String get message =>
      'Server row $serverName is already held on this device by another '
      'record with unsent changes ($otherMobileUuid); resolve one of them';
  @override
  ErrorCode toErrorCode() => ErrorCode.VALIDATION;
  @override
  String toString() => message;
}

/// Generic server-side rejection. Subtype derived from Frappe's
/// `exc_type` JSON field when present, falling back to HTTP status.
class ServerRejection extends PushError {
  final int status;
  final String rawBody;
  ServerRejection({required this.status, required this.rawBody});

  /// Frappe's human-readable reason, followed by the status for our own
  /// debugging — e.g.
  /// `This scheme application's follow-up flow is already closed … (status=417)`.
  ///
  /// This used to return `'ServerRejection status=$status'` and throw [rawBody]
  /// away. That string is what gets stored on the outbox row and shown to the
  /// surveyor, so a rejection carrying a perfectly clear explanation surfaced as
  /// `ServerRejection status=417` with no indication of what to change
  /// (SWF-2026-69164; seen again 2026-07-30 on a scheme follow-up whose server
  /// message said exactly why it was refused).
  ///
  /// The consumer's error classifier already knows how to unpack
  /// `_server_messages` / `exception`, but only ever receives this string — so
  /// the extraction has to happen here, at the point the body is still in hand.
  /// Falls back to the bare status line when the body has nothing usable, so
  /// the value is never empty.
  @override
  String get message {
    final reason = _humanReason();
    return reason == null
        ? 'ServerRejection status=$status'
        : '$reason (status=$status)';
  }

  /// Pulls the surveyor-facing sentence out of a Frappe error envelope.
  ///
  /// `_server_messages` is a JSON-encoded LIST of JSON-encoded maps — double
  /// encoded — which is why it needs decoding twice. Falls back to `exception`
  /// (`frappe.exceptions.ValidationError: <text>`) and then to `message`.
  String? _humanReason() {
    Map<String, dynamic>? body;
    try {
      body = jsonDecode(rawBody) as Map<String, dynamic>?;
    } catch (_) {
      return null;
    }
    if (body == null) return null;

    final sm = body['_server_messages'];
    if (sm is String && sm.trim().isNotEmpty) {
      try {
        final outer = jsonDecode(sm);
        if (outer is List) {
          final parts = <String>[];
          for (final entry in outer) {
            if (entry is String) {
              try {
                final inner = jsonDecode(entry);
                if (inner is Map && inner['message'] is String) {
                  final m = (inner['message'] as String).trim();
                  if (m.isNotEmpty) parts.add(_stripHtml(m));
                  continue;
                }
              } catch (_) {
                // not JSON — take the raw entry
              }
              final t = entry.trim();
              if (t.isNotEmpty) parts.add(_stripHtml(t));
            }
          }
          if (parts.isNotEmpty) return parts.join(' ');
        }
      } catch (_) {
        // fall through to the other fields
      }
    }

    for (final key in const ['exception', 'message']) {
      final v = body[key];
      if (v is String && v.trim().isNotEmpty) {
        // 'frappe.exceptions.ValidationError: Age must be…' -> 'Age must be…'
        final m = RegExp(
          r'^[\w.]*(?:Error|Exception):\s*(.+)$',
          dotAll: true,
        ).firstMatch(v.trim());
        final text = (m != null ? m.group(1)! : v).trim();
        if (text.isNotEmpty) return _stripHtml(text);
      }
    }
    return null;
  }

  /// Frappe messages routinely carry markup (`<b>`, `<br>`, links). The outbox
  /// value is rendered as plain text, so strip tags rather than show them.
  static String _stripHtml(String s) => s
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), ' ')
      .replaceAll(RegExp(r'<[^>]+>'), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  @override
  ErrorCode toErrorCode() {
    Map<String, dynamic>? body;
    try {
      body = jsonDecode(rawBody) as Map<String, dynamic>?;
    } catch (e, st) {
      debugPrint('ServerRejection.toErrorCode: jsonDecode failed — $e\n$st');
      body = null;
    }
    final exc = body?['exc_type'] as String?;
    switch (exc) {
      case 'PermissionError':
        return ErrorCode.PERMISSION_DENIED;
      case 'ValidationError':
        return ErrorCode.VALIDATION;
      case 'MandatoryError':
        return ErrorCode.MANDATORY;
      case 'TimestampMismatchError':
        return ErrorCode.TIMESTAMP_MISMATCH;
      case 'LinkExistsError':
        return ErrorCode.LINK_EXISTS;
    }
    if (status == 403) return ErrorCode.PERMISSION_DENIED;
    if (status == 417) return ErrorCode.VALIDATION;
    return ErrorCode.UNKNOWN;
  }
}

/// Maps a raw [FrappeException] thrown by the HTTP `send` boundary into the
/// [PushError] the engine's `_process` matrix understands. Without this the
/// consumer's `client.document.*` calls throw `NetworkException` /
/// `AuthException` / `ValidationException` / `ApiException` straight through
/// the dispatch loop into the catch-all → every real-world failure would be
/// recorded as `UNKNOWN`.
///
/// - [NetworkException] (offline/timeout, wrapped by RestHelper) → [NetworkError]
///   so the dispatch loop's own `on NetworkError` clause runs its backoff.
/// - [AuthException] 401 → [AuthError] (session-expiry, transient).
/// - [AuthException] 403 → [ServerRejection] (→ PERMISSION_DENIED).
/// - [ValidationException] → [ServerRejection] carrying the error body so
///   `exc_type` derives VALIDATION / MANDATORY — EXCEPT a `check_if_latest`
///   conflict, which becomes a [TimestampMismatchError] (see below).
/// - [ApiException] / other → [ServerRejection] carrying whatever detail is
///   available.
///
/// Frappe's `TimestampMismatchError` subclasses `ValidationError`, so it
/// arrives as an ordinary HTTP 417 and RestHelper wraps it in a
/// [ValidationException] like any other validation failure. Flattening it to a
/// [ServerRejection] made `PushEngine._process`'s `on TimestampMismatchError`
/// clause unreachable, so the three-way merge + retry-once cycle never ran:
/// conflicts went straight to `markFailed`, and because the local `modified`
/// is only written back on a successful push, a user Retry re-sent the same
/// stale stamp and failed identically every time. Detecting it here is what
/// makes that recovery path live.
PushError translateFrappeException(FrappeException e) {
  if (e is NetworkException) return NetworkError(message: e.message);
  if (e is AuthException) {
    return e.statusCode == 401
        ? AuthError(message: e.message)
        : ServerRejection(
            status: e.statusCode ?? 403,
            rawBody: jsonEncode({'message': e.message}),
          );
  }
  if (e is ValidationException) {
    final mismatch = _asTimestampMismatch(e);
    if (mismatch != null) return mismatch;
    final duplicate = _asDuplicateEntry(e.errors, e.message);
    if (duplicate != null) return duplicate;
    return ServerRejection(
      status: 417,
      rawBody: jsonEncode(e.errors ?? {'message': e.message}),
    );
  }
  if (e is ApiException) {
    final duplicate = _asDuplicateEntry(e.details, e.message);
    if (duplicate != null) return duplicate;
    return ServerRejection(
      status: e.statusCode ?? 0,
      rawBody: _encodeBody(e.details, e.message),
    );
  }
  return ServerRejection(
    status: e.statusCode ?? 0,
    rawBody: jsonEncode({'message': e.message}),
  );
}

/// Matches Frappe's `check_if_latest` message, e.g.
///
/// ```text
/// Error: SA-2026-3004531 (Scheme Application) has been modified after you
/// have opened it (2026-08-04 19:33:11.775698, 2026-08-04 19:33:25.048539).
/// Please refresh to get the latest document.
/// ```
///
/// The first captured stamp is the value actually in the database — the one a
/// refetch will return. The second is the server's clock at the moment of
/// rejection, NOT the value the device sent: in `Document.check_if_latest`
/// Frappe interpolates `self.modified` after `set_user_and_timestamp()` has
/// already overwritten it, while the comparison itself is against
/// `self._original_modified`. Only the first is useful to us.
///
/// Verified against a real rejection on staging 2026-08-05 — see the fixture
/// in `test/sync/push_error_test.dart`. (Line numbers in `document.py` move
/// between Frappe versions, so this cites the method, not a line.)
final _timestampMismatchPattern = RegExp(
  r'has been modified after you have opened it'
  r'(?:\s*\(\s*([\d\-]+ [\d:.]+)\s*,)?',
  caseSensitive: false,
);

/// Recognises a Frappe `check_if_latest` conflict inside a 417.
///
/// `exc_type` is the primary signal and is normally present: a real staging
/// rejection (2026-08-05) carries `"exc_type": "TimestampMismatchError"` at the
/// top level, and `RestHelper` passes the whole decoded body through as
/// [ValidationException.errors] whenever it is a Map.
///
/// The message-text fallback covers the case where it is NOT a Map — a proxy
/// HTML error page, or any non-JSON body — since `RestHelper` then passes
/// `null` for `errors` and the collapsed sentence is all that is left.
///
/// Returns null for every other validation failure so ordinary rejections keep
/// their VALIDATION handling.
TimestampMismatchError? _asTimestampMismatch(ValidationException e) {
  final excType = e.errors?['exc_type']?.toString();
  final haystack = '${e.message} ${e.errors ?? ''}';
  final match = _timestampMismatchPattern.firstMatch(haystack);
  if (excType != 'TimestampMismatchError' && match == null) return null;
  return TimestampMismatchError(serverModified: match?.group(1));
}

/// MariaDB's unique-key text, e.g. `Duplicate entry '7f1c' for key
/// 'mobile_uuid'`. The key name is the index name, which Frappe derives from
/// the fieldname for a `unique: 1` field.
final _duplicateMobileUuidKeyPattern = RegExp(
  r"duplicate entry '[^']*' for key '[^']*mobile_uuid[^']*'",
  caseSensitive: false,
);

/// Recognises a server refusal that means "this record is already here", so
/// the engine's `_resolveDuplicate` can link the phone to the existing row.
///
/// Before SPEC-0030 E2 nothing produced [DuplicateEntryError], so that path
/// was dead code and every such refusal left a failed "Not synced" card. Three
/// shapes, from Frappe's `base_document.py`:
///
///   * `exc_type: DuplicateEntryError` (HTTP 409) — a primary-key clash.
///   * `exc_type: UniqueValidationError` (HTTP 417) whose body names the
///     `mobile_uuid` key or its "Mobile UUID" label — the unique index SAF and
///     DAF carry. A unique clash on any OTHER field is a real data problem and
///     stays a ServerRejection.
///   * no `exc_type` (a body that was not a JSON map) but the raw MariaDB
///     text for the `mobile_uuid` key.
DuplicateEntryError? _asDuplicateEntry(dynamic body, String message) {
  final excType = body is Map ? body['exc_type']?.toString() : null;
  final haystack = '$message ${body ?? ''}';
  // Matched narrowly (the key clause or the "must be unique" sentence), not on
  // any mention of mobile_uuid, so a clash on another field whose body happens
  // to carry the uuid is not mistaken for a repeat.
  final namesMobileUuid =
      _duplicateMobileUuidKeyPattern.hasMatch(haystack) ||
      RegExp(
        r'mobile[_ ]uuid must be unique',
        caseSensitive: false,
      ).hasMatch(haystack);
  if (excType == 'DuplicateEntryError') {
    return DuplicateEntryError(namesMobileUuid: namesMobileUuid);
  }
  if (excType == 'UniqueValidationError' && namesMobileUuid) {
    return DuplicateEntryError(namesMobileUuid: true);
  }
  if (excType == null && _duplicateMobileUuidKeyPattern.hasMatch(haystack)) {
    return DuplicateEntryError(namesMobileUuid: true);
  }
  return null;
}

/// Best-effort JSON encode of an [ApiException]'s `details` (which may be a
/// decoded Map/List, a raw String, or null). Falls back to a message map on
/// null or a non-encodable value so `ServerRejection.toErrorCode` always has
/// valid JSON to parse.
String _encodeBody(dynamic details, String message) {
  if (details == null) return jsonEncode({'message': message});
  try {
    return jsonEncode(details);
  } catch (_) {
    return jsonEncode({'message': message});
  }
}
