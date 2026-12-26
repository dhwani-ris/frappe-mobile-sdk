import 'package:flutter/material.dart';

/// Hard-gate dialog shown after the user picks `Log out anyway` in
/// [showLogoutGuardDialog]. The user must type `LOGOUT` (case-sensitive,
/// trimmed) before the destructive button activates. Spec §7.2 + §7.5.
///
/// Pass null for [perDoctypeCounts] when the counts could not be read; the
/// dialog then says that unsynced records may be lost instead of naming a number.
///
/// Returns true if the user confirmed; false on Cancel or back-button.
/// Caller is responsible for actually running the logout + AtomicWipe
/// sequence.
Future<bool> showForceLogoutConfirm(
  BuildContext ctx, {
  required Map<String, int>? perDoctypeCounts,
  int attachmentCount = 0,
}) async {
  final r = await showDialog<bool>(
    context: ctx,
    builder: (c) => _ForceLogoutDialog(
      perDoctypeCounts: perDoctypeCounts,
      attachmentCount: attachmentCount,
    ),
  );
  return r ?? false;
}

class _ForceLogoutDialog extends StatefulWidget {
  final Map<String, int>? perDoctypeCounts;
  final int attachmentCount;
  const _ForceLogoutDialog({
    required this.perDoctypeCounts,
    required this.attachmentCount,
  });
  @override
  State<_ForceLogoutDialog> createState() => _ForceLogoutDialogState();
}

class _ForceLogoutDialogState extends State<_ForceLogoutDialog> {
  final _ctl = TextEditingController();

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext ctx) {
    final counts = widget.perDoctypeCounts;
    final total = counts?.values.fold<int>(0, (a, b) => a + b);
    return AlertDialog(
      title: Text(
        total == null
            ? 'Lose any unsynced records?'
            : total == 0
            ? 'Lose ${widget.attachmentCount} files not uploaded?'
            : 'Lose $total unsynced records?',
      ),
      scrollable: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (counts == null)
            const Text(
              'This permanently deletes everything on this device. The number '
              'of unsynced records could not be read.',
            )
          else ...[
            const Text('This permanently deletes work that was never synced:'),
            const SizedBox(height: 8),
            ...counts.entries.map((e) => Text('  • ${e.key}: ${e.value}')),
            if (widget.attachmentCount > 0)
              Text('  • Files not uploaded: ${widget.attachmentCount}'),
          ],
          const SizedBox(height: 12),
          const Text('Type LOGOUT to confirm.'),
          const SizedBox(height: 4),
          TextField(
            controller: _ctl,
            onChanged: (_) => setState(() {}),
            decoration: const InputDecoration(border: OutlineInputBorder()),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          onPressed: _ctl.text.trim() == 'LOGOUT'
              ? () => Navigator.pop(ctx, true)
              : null,
          style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
          child: const Text('Logout & Wipe'),
        ),
      ],
    );
  }
}
