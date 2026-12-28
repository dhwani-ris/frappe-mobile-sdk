import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/frappe_mobile_sdk.dart';

/// `SyncController.syncNow` takes a [SyncMode], so an app needs the name.
/// Only the public library is imported here: without the export this file does
/// not compile.
void main() {
  test('an app can ask SyncController for a push alone', () {
    Future<void> pushOnly(SyncController controller) =>
        controller.syncNow(mode: SyncMode.pushOnly);

    expect(pushOnly, isA<Function>());
    expect(SyncMode.values, [
      SyncMode.full,
      SyncMode.pushOnly,
      SyncMode.pullOnly,
    ]);
  });

  test('an app can build its own logout screen', () {
    Future<UnsyncedWork> unsynced(FrappeSDK sdk) => sdk.unsyncedWork();

    expect(unsynced, isA<Function>());
    expect(confirmLogout, isA<Function>());
    const work = UnsyncedWork(documents: {'Task': 2}, attachments: 1);
    expect(work.documentCount, 2);
    expect(work.isEmpty, isFalse);
  });
}
