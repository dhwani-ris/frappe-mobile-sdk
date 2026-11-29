// Fix B — `translateFrappeException()` maps the raw HTTP-boundary
// FrappeException hierarchy into the PushError the engine's error matrix
// understands. Without translation every real-world failure (the consumer's
// `client.document.*` calls throw NetworkException / AuthException /
// ValidationException / ApiException straight through) would land in the
// catch-all and be recorded as UNKNOWN.
//
// Proof mapping (plan §Fix B / T-B5): 401 → AUTH, 403 → PERMISSION_DENIED,
// ValidationException / ApiException → ServerRejection, NetworkException →
// NetworkError.
import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/api/exceptions.dart';
import 'package:frappe_mobile_sdk/src/models/outbox_row.dart';
import 'package:frappe_mobile_sdk/src/sync/push_error.dart';

void main() {
  group('translateFrappeException', () {
    test('NetworkException → NetworkError (NETWORK, transient)', () {
      final e = translateFrappeException(NetworkException('offline'));
      expect(e, isA<NetworkError>());
      expect(e.toErrorCode(), ErrorCode.NETWORK);
    });

    test('AuthException 401 → AuthError (AUTH, transient)', () {
      final e = translateFrappeException(AuthException('session expired', 401));
      expect(e, isA<AuthError>());
      expect(e.toErrorCode(), ErrorCode.AUTH);
    });

    test('AuthException 403 → ServerRejection (PERMISSION_DENIED)', () {
      final e = translateFrappeException(AuthException('forbidden', 403));
      expect(e, isA<ServerRejection>());
      expect(e.toErrorCode(), ErrorCode.PERMISSION_DENIED);
    });

    test('ValidationException → ServerRejection (VALIDATION)', () {
      final e = translateFrappeException(
        ValidationException('Required', {'name': 'required'}),
      );
      expect(e, isA<ServerRejection>());
      expect(e.toErrorCode(), ErrorCode.VALIDATION);
    });

    test('ApiException 500 → ServerRejection (UNKNOWN → transient budget)', () {
      final e = translateFrappeException(ApiException('boom', 500));
      expect(e, isA<ServerRejection>());
      // No exc_type + non-403/417 status → UNKNOWN. UNKNOWN is deliberately
      // in the transient auto-retry set so real-world field failures recover.
      expect(e.toErrorCode(), ErrorCode.UNKNOWN);
    });

    test('bare FrappeException → ServerRejection (fallback, UNKNOWN)', () {
      final e = translateFrappeException(FrappeException('weird', 599));
      expect(e, isA<ServerRejection>());
      expect(e.toErrorCode(), ErrorCode.UNKNOWN);
    });

    test('ServerRejection derives PERMISSION_DENIED from exc_type', () {
      // Frappe surfaces a structured body; the exc_type wins over the status.
      final e = translateFrappeException(
        ApiException('denied', 500, {'exc_type': 'PermissionError'}),
      );
      expect(e, isA<ServerRejection>());
      expect(e.toErrorCode(), ErrorCode.PERMISSION_DENIED);
    });
  });

  // SPEC-0030 E2: a server duplicate refusal must reach the engine as a
  // DuplicateEntryError so `_resolveDuplicate` links the phone to the row the
  // server already holds. Before this, every such refusal became a
  // ServerRejection and left a failed "Not synced" card on the phone.
  group('translateFrappeException — duplicate refusals (SPEC-0030 E2)', () {
    test('SDK_MAPS_DUPLICATE_ENTRY_409: exc_type DuplicateEntryError', () {
      final e = translateFrappeException(
        ApiException('Duplicate', 409, {
          'exc_type': 'DuplicateEntryError',
          'exception':
              "frappe.exceptions.DuplicateEntryError: ('Scheme Application', "
              "'SA-1', IntegrityError(1062, \"Duplicate entry 'SA-1' for key "
              "'PRIMARY'\"))",
        }),
      );
      expect(e, isA<DuplicateEntryError>());
      // v1.1 M3: a PRIMARY-key clash (naming series) committed nothing.
      expect((e as DuplicateEntryError).namesMobileUuid, isFalse);
    });

    test('SDK_MAPS_UNIQUE_MOBILE_UUID_417: UniqueValidationError on mobile_uuid',
        () {
      // Shape of Frappe's show_unique_validation_message on a DAF repeat.
      final e = translateFrappeException(
        ValidationException('Mobile UUID must be unique', {
          'exc_type': 'UniqueValidationError',
          'exception':
              "frappe.exceptions.UniqueValidationError: ('Document Application "
              "Followup', 'DAF-9', IntegrityError(1062, \"Duplicate entry "
              "'7f1c' for key 'mobile_uuid'\"))",
          '_server_messages':
              '["{\\"message\\": \\"Mobile UUID must be unique\\"}"]',
        }),
      );
      expect(e, isA<DuplicateEntryError>());
      expect((e as DuplicateEntryError).namesMobileUuid, isTrue);
    });

    test('SDK_MAPS_DUPLICATE_TEXT_FALLBACK: no exc_type, MariaDB text only', () {
      final e = translateFrappeException(
        ApiException(
          "Duplicate entry '7f1c' for key 'mobile_uuid'",
          500,
          "IntegrityError(1062, \"Duplicate entry '7f1c' for key 'mobile_uuid'\")",
        ),
      );
      expect(e, isA<DuplicateEntryError>());
    });

    test('SDK_OTHER_UNIQUE_STAYS_VALIDATION: unique clash on another field', () {
      final e = translateFrappeException(
        ValidationException('Aadhaar Number must be unique', {
          'exc_type': 'UniqueValidationError',
          'exception':
              "frappe.exceptions.UniqueValidationError: ('Member', 'M-1', "
              "IntegrityError(1062, \"Duplicate entry '1234' for key "
              "'aadhaar_number'\"))",
        }),
      );
      expect(e, isA<ServerRejection>());
      expect(e.toErrorCode(), ErrorCode.VALIDATION);
    });
  });
}
