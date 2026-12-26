// Complements sync_error_banner_test.dart by exercising the message-parsing
// branches: prefix stripping, ". Errors:" / traceback trailer cutoff, raw vs
// canned-fallback detail choice, and the lifecycle states (pending/in_flight/done).
import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/models/outbox_row.dart';
import 'package:frappe_mobile_sdk/src/ui/widgets/sync_error_banner.dart';

OutboxRow _row({
  required OutboxState state,
  ErrorCode? errorCode,
  String? errorMessage,
}) => OutboxRow(
  id: 1,
  doctype: 'X',
  mobileUuid: 'u',
  operation: OutboxOperation.insert,
  state: state,
  retryCount: 0,
  errorCode: errorCode,
  errorMessage: errorMessage,
  createdAt: DateTime.utc(2026, 1, 1),
);

void main() {
  group('first-line extraction', () {
    test('strips "ValidationException: " prefix', () {
      final t = humanizeOutboxError(
        _row(
          state: OutboxState.failed,
          errorCode: ErrorCode.VALIDATION,
          errorMessage: 'ValidationException: Email is required',
        ),
      );
      expect(t.headline, 'Email is required');
    });

    test('strips "frappe.exceptions.LinkValidationError: " prefix', () {
      final t = humanizeOutboxError(
        _row(
          state: OutboxState.failed,
          errorCode: ErrorCode.LINK_EXISTS,
          errorMessage:
              'frappe.exceptions.LinkValidationError: Could not find Bank',
        ),
      );
      expect(t.headline, 'Could not find Bank');
    });

    test('truncates at ". Errors:" trailer', () {
      final t = humanizeOutboxError(
        _row(
          state: OutboxState.failed,
          errorCode: ErrorCode.VALIDATION,
          errorMessage:
              'ValidationException: Bad row. Errors: {exception: noise}',
        ),
      );
      expect(t.headline, 'Bad row');
    });

    test('truncates at "\\nTraceback" trailer', () {
      final t = humanizeOutboxError(
        _row(
          state: OutboxState.failed,
          errorCode: ErrorCode.UNKNOWN,
          errorMessage:
              'Exception: Something failed\nTraceback (most recent...',
        ),
      );
      expect(t.headline, 'Something failed');
    });

    test('takes only the first line of multi-line messages', () {
      final t = humanizeOutboxError(
        _row(
          state: OutboxState.failed,
          errorCode: ErrorCode.VALIDATION,
          errorMessage: 'ValidationException: first\nsecond\nthird',
        ),
      );
      expect(t.headline, 'first');
    });

    test('strips trailing period from headline', () {
      final t = humanizeOutboxError(
        _row(
          state: OutboxState.failed,
          errorCode: ErrorCode.VALIDATION,
          errorMessage: 'ValidationException: Bad data.',
        ),
      );
      expect(t.headline, 'Bad data');
    });
  });

  group('detail fallback', () {
    test('empty errorMessage uses canned detail for blocked state', () {
      final t = humanizeOutboxError(_row(state: OutboxState.blocked));
      expect(t.detail, contains('not reached the server'));
    });

    test('non-empty errorMessage is used as detail verbatim', () {
      const raw = 'ValidationException: Bad. Errors: {trail: a lot of noise}';
      final t = humanizeOutboxError(
        _row(
          state: OutboxState.failed,
          errorCode: ErrorCode.VALIDATION,
          errorMessage: raw,
        ),
      );
      // The full raw string is preserved as the expanded detail.
      expect(t.detail, raw);
    });

    test('failed + TIMEOUT empty message uses NETWORK canned detail', () {
      final t = humanizeOutboxError(
        _row(state: OutboxState.failed, errorCode: ErrorCode.TIMEOUT),
      );
      expect(t.detail, contains('connect long enough'));
    });

    test('failed + UNKNOWN empty message uses generic fallback', () {
      final t = humanizeOutboxError(
        _row(state: OutboxState.failed, errorCode: ErrorCode.UNKNOWN),
      );
      expect(t.headline, 'Sync failed');
      expect(t.detail, contains('unspecified reason'));
    });

    test('failed with null errorCode uses generic fallback', () {
      final t = humanizeOutboxError(_row(state: OutboxState.failed));
      expect(t.headline, 'Sync failed');
    });
  });

  group('non-failed lifecycle states map to "Sync in progress"', () {
    test('pending', () {
      final t = humanizeOutboxError(_row(state: OutboxState.pending));
      expect(t.headline, 'Sync in progress');
    });

    test('inFlight', () {
      final t = humanizeOutboxError(_row(state: OutboxState.inFlight));
      expect(t.headline, 'Sync in progress');
    });

    test('done', () {
      final t = humanizeOutboxError(_row(state: OutboxState.done));
      expect(t.headline, 'Sync in progress');
    });
  });

  test('blocked + non-empty raw uses the server line as headline', () {
    final t = humanizeOutboxError(
      _row(
        state: OutboxState.blocked,
        errorMessage: 'Dependency CUST-1 not yet pushed',
      ),
    );
    expect(t.headline, 'Dependency CUST-1 not yet pushed');
  });

  test(
    'blocked: the headline is the reason, without the names for the log',
    () {
      String headline(String message) => humanizeOutboxError(
        _row(state: OutboxState.blocked, errorMessage: message),
      ).headline;
      expect(
        headline(
          'BlockedByUpstream field=photo target=File/a b.jpg '
          '— a b.jpg (photo) — too large',
        ),
        'a b.jpg (photo) — too large',
      );
      expect(
        headline('BlockedByUpstream field=customer target=Customer/7f3e'),
        'Waiting for a related record to sync',
      );
    },
  );

  group('technical text never becomes the headline', () {
    OutboxErrorText text(
      String message, {
      OutboxState state = OutboxState.failed,
      ErrorCode? code,
    }) => humanizeOutboxError(
      _row(state: state, errorCode: code, errorMessage: message),
    );

    const closed =
        'ClientException: Connection closed before full header was received, '
        'uri=https://example.com/api/resource/Task/T-1';
    const tooLarge =
        'ApiException: 413 Request Entity Too Large. (Status: 413) '
        'Details: <!doctype html>\n<html lang=en>\n<title>413</title>';

    test('a lost connection, with or without an error code', () {
      for (final code in [ErrorCode.NETWORK, ErrorCode.TIMEOUT, null]) {
        expect(text(closed, code: code).headline, 'Could not reach the server');
      }
    });

    test(
      'a lost connection explains itself and keeps the text for support',
      () {
        final detail = text(closed, code: ErrorCode.NETWORK).detail;
        expect(detail, startsWith('The device could not connect long enough'));
        expect(detail, contains(closed));
      },
    );

    test('a lost connection while a file was uploading', () {
      expect(
        text(
          'BlockedByUpstream field=photo target=File/a.jpg — a.jpg (photo) — '
          'NetworkException: Upload failed: $closed',
          state: OutboxState.blocked,
        ).headline,
        'a.jpg (photo) — Could not reach the server',
      );
    });

    test('a file the server refused for its size', () {
      expect(
        text(
          'BlockedByUpstream field=photo target=File/a (1).jpg — '
          'a (1).jpg (photo) — $tooLarge',
          state: OutboxState.blocked,
        ).headline,
        'a (1).jpg (photo) — Too large for the server',
      );
      expect(text(tooLarge).headline, 'Too large for the server');
    });

    test('an HTML error page falls back to the text for the error code', () {
      expect(
        text(
          'ApiException: <html><body>Bad gateway</body></html> (Status: 502) '
          'Details: <html>',
          code: ErrorCode.NETWORK,
        ).headline,
        'Could not reach the server',
      );
      expect(
        text(
          'BlockedByUpstream field=photo target=File/a.jpg — a.jpg (photo) — '
          'ApiException: <html> (Status: 500) Details: <html>',
          state: OutboxState.blocked,
        ).headline,
        'a.jpg (photo) — Could not be uploaded',
      );
    });

    test('a message written for the user stays as it is', () {
      expect(
        text(
          'NetworkException: No internet connection',
          code: ErrorCode.NETWORK,
        ).headline,
        'No internet connection',
      );
      expect(
        text(
          'ApiException: Village is not active (Status: 409) Details: {a: b}',
        ).headline,
        'Village is not active',
      );
      expect(
        text('Rate must be < 5 and > 1', code: ErrorCode.VALIDATION).headline,
        'Rate must be < 5 and > 1',
      );
    });
  });

  test('conflict + non-empty raw uses the server line', () {
    final t = humanizeOutboxError(
      _row(
        state: OutboxState.conflict,
        errorMessage: 'TimestampMismatchError: modified mismatch',
      ),
    );
    expect(t.headline, 'modified mismatch');
  });
}
