import 'package:flutter/material.dart';

import '../../models/unsynced_work.dart';
import '../../sdk/frappe_sdk.dart';
import '../../services/sync_controller.dart';
import '../../utils/sdk_log.dart';
import '../../utils/translate.dart';
import '../widgets/screen_helpers.dart';
import 'force_logout_confirm.dart';
import 'logout_guard_dialog.dart';

/// Asks whether to log out, and protects work that exists only on this device.
///
/// - Nothing unsynced: one plain confirmation.
/// - Something unsynced: offers to sync first. Discarding it needs the user to
///   type LOGOUT.
/// - The local database cannot be read: says so, and discarding needs the same
///   typed confirmation. It is never treated as "nothing to lose".
///
/// Returns true when the caller may call [FrappeSDK.logout], which wipes the
/// device without asking. [syncNow] replaces the default push.
Future<bool> confirmLogout(
  BuildContext context,
  FrappeSDK sdk, {
  Future<void> Function()? syncNow,
}) async {
  while (true) {
    UnsyncedWork? work;
    try {
      work = await sdk.unsyncedWork();
    } catch (e, st) {
      sdkLog('confirmLogout: unsynced work could not be read — $e\n$st');
    }
    if (!context.mounted) return false;

    if (work == null) {
      final goOn = await showConfirmDialog(
        context,
        title: sdkTr('Unsynced work could not be checked'),
        content: sdkTr(
          'The records on this device could not be read. Logging out deletes '
          'them, and any that were not synced are lost. Ask for help before '
          'you go on.',
        ),
        confirmLabel: sdkTr('Log out anyway'),
        cancelLabel: sdkTr('Cancel'),
        confirmColor: Colors.red,
      );
      if (goOn != true || !context.mounted) return false;
      return showForceLogoutConfirm(context, perDoctypeCounts: null);
    }

    if (work.isEmpty) {
      final confirmed = await showConfirmDialog(
        context,
        title: 'Logout',
        content: 'Are you sure you want to logout?',
        confirmLabel: 'Logout',
        confirmColor: const Color(0xFFD32F2F),
      );
      return confirmed == true;
    }

    final action = await showLogoutGuardDialog(
      context,
      unsyncedCount: work.documentCount,
      attachmentCount: work.attachments,
    );
    if (!context.mounted) return false;
    switch (action) {
      case LogoutGuardAction.cancel:
        return false;
      case LogoutGuardAction.logoutAnyway:
        return showForceLogoutConfirm(
          context,
          perDoctypeCounts: work.documents,
          attachmentCount: work.attachments,
        );
      case LogoutGuardAction.syncNow:
        await _sync(context, sdk, syncNow);
        if (!context.mounted) return false;
      // Loops: whatever is still unsynced is counted and shown again.
    }
  }
}

Future<void> _sync(
  BuildContext context,
  FrappeSDK sdk,
  Future<void> Function()? syncNow,
) async {
  final dismiss = showLoadingDialog(context);
  try {
    if (syncNow != null) {
      await syncNow();
    } else if (sdk.syncController case final controller?) {
      await controller.syncNow(mode: SyncMode.pushOnly);
    } else {
      await sdk.sync.pushSync();
    }
  } catch (e, st) {
    sdkLog('confirmLogout: sync failed — $e\n$st');
    if (context.mounted) {
      showStatusSnackBar(
        context,
        sdkTr('Sync error: {0}', [e]),
        severity: SnackBarSeverity.error,
      );
    }
  } finally {
    if (context.mounted) dismiss();
  }
}
