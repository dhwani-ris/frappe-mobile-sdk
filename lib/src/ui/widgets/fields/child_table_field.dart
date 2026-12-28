import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';
import '../../../models/doc_field.dart';
import '../../../models/doc_type_meta.dart';
import '../../../services/mobile_creation_capture.dart';
import '../../../utils/mobile_creation_stamp.dart';
import '../form_builder.dart' show FrappeFormBuilder;
import '../pending_field_work.dart' show FieldWorkWaitScope;
import '../screen_helpers.dart';
import 'child_table_cells.dart';

/// Lays the [submitted] values over the pre-edit [original] row, so everything
/// the row form did not submit stays as it was.
///
/// That is the row's identity (`mobile_uuid`, `name`): without it a re-saved
/// row gets a fresh local key and its queued attachment is orphaned. It is also
/// every field the form left out because it is hidden, by `hidden` or by
/// `depends_on`: the server stores the row it is sent, so those values would be
/// cleared. Desk and the parent form keep them too.
///
/// A submitted value always wins, blanks included, except a blank identity.
Map<String, dynamic> preserveChildIdentity(
  Map<String, dynamic> original,
  Map<String, dynamic> submitted,
) {
  const identityKeys = ['mobile_uuid', 'name'];
  const localFlag = '__is_local';
  final out = <String, dynamic>{...original, ...submitted};
  for (final k in original.keys) {
    // The flag describes the link's old value. Kept next to a new one, it
    // would make the push wait for a record that does not exist.
    if (!k.endsWith(localFlag) || submitted.containsKey(k)) continue;
    final link = k.substring(0, k.length - localFlag.length);
    if (out[link] != original[link]) out.remove(k);
  }
  for (final k in identityKeys) {
    if (out[k] == null && original[k] != null) out[k] = original[k];
  }
  return out;
}

/// Builds the form widget for a child table row (add/edit dialog or bottom sheet).
/// [registerSubmit] is called with the form's submit handler so the host can show Save/Cancel.
typedef ChildTableFormBuilder =
    Widget Function(
      DocTypeMeta childMeta,
      Map<String, dynamic>? initialData,
      void Function(Map<String, dynamic>) onSubmit, {
      void Function(void Function() submit)? registerSubmit,
      bool readOnly,
    });

/// Returns optional guidance to show above a child row form, or null for none.
///
/// [row] is null for the Add sheet and the existing row map for View/Edit, so a
/// host can scope guidance to rows that have not reached the server yet.
typedef ChildRowNoticeBuilder =
    String? Function(
      String childDoctype,
      String parentFieldname,
      Map<String, dynamic>? row,
    );

/// Widget for Table (child table) field type.
/// Shows a list of rows; Add/Edit open a dialog with the form built by [formBuilder].
class ChildTableField extends StatelessWidget {
  final DocField field;
  final List<dynamic> value;
  final ValueChanged<List<dynamic>>? onChanged;
  final bool enabled;
  final Future<DocTypeMeta> Function(String doctype)? getMeta;
  final ChildTableFormBuilder? formBuilder;
  final String? errorText;

  /// Resolves a Link cell to the linked document's title. Null renders raw ids.
  final LinkTitleResolver? resolveLinkTitle;

  /// Supplies optional guidance rendered above a child row form.
  final ChildRowNoticeBuilder? rowNoticeBuilder;

  /// Captures a NEW row's `mobile_created_at` / `mobile_latitude_longitude`
  /// when Add Row is tapped. Null disables row-level capture entirely.
  final MobileCreationCapture? creationCapture;

  const ChildTableField({
    super.key,
    required this.field,
    required this.value,
    this.onChanged,
    this.enabled = true,
    this.getMeta,
    this.formBuilder,
    this.errorText,
    this.resolveLinkTitle,
    this.rowNoticeBuilder,
    this.creationCapture,
  });

  @override
  Widget build(BuildContext context) {
    final listValue = value;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Expanded(
              child: Text(
                // `displayLabel`, not `label ?? fieldname`: server metadata
                // routinely omits a label on child Table fields, and the raw
                // fieldname then becomes the heading an operator reads —
                // "assaying_parameters" instead of "Assaying Parameters".
                // `??` also cannot catch a label that is present but empty or
                // zero-width, which `displayLabel` handles.
                field.displayLabel.isEmpty ? 'Table' : field.displayLabel,
                style: Theme.of(context).textTheme.titleMedium,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                softWrap: true,
              ),
            ),
            if (enabled &&
                !field.readOnly &&
                !field.cannotAddRows &&
                onChanged != null)
              TextButton.icon(
                onPressed: () => _showAddRowDialog(context, listValue),
                icon: const Icon(Icons.add, size: 20),
                label: const Text('Add Row'),
              ),
          ],
        ),
        const SizedBox(height: 8),
        if (listValue.isEmpty)
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              border: Border.all(color: Colors.grey.shade300),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Center(
              child: Text(
                'No records added',
                style: TextStyle(color: Colors.grey.shade600),
              ),
            ),
          )
        else
          ListView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: listValue.length,
            itemBuilder: (context, index) {
              final row = listValue[index] is Map<String, dynamic>
                  ? listValue[index] as Map<String, dynamic>
                  : <String, dynamic>{};
              return Card(
                margin: const EdgeInsets.only(bottom: 8),
                child: ListTile(
                  title: _RowTitle(
                    row: row,
                    index: index,
                    resolve: _rowDisplay,
                    cellsColumn: _cellsColumn,
                  ),
                  // The declared columns already carry the values a subtitle
                  // would repeat, so it is folded into the title builder above
                  // and rendered only when the child declares no columns.
                  subtitle: null,
                  trailing:
                      enabled &&
                          !field.readOnly &&
                          !field.cannotDeleteRows &&
                          onChanged != null
                      ? IconButton(
                          icon: const Icon(Icons.delete, color: Colors.red),
                          onPressed: () {
                            final newList = List<dynamic>.from(listValue);
                            newList.removeAt(index);
                            onChanged!(newList);
                          },
                        )
                      : null,
                  // Null when [_showRowDialog] would bail out at its own
                  // guard. Making `onTap` unconditional gave those rows an ink
                  // splash and nothing else — a dead tile that looks live.
                  // The condition mirrors that guard exactly; keep them in
                  // step.
                  onTap: _canOpenRowDialog(listValue)
                      ? () => _showRowDialog(
                          context,
                          index,
                          listValue,
                          row,
                          isReadOnly:
                              !enabled || field.readOnly || onChanged == null,
                        )
                      : null,
                ),
              );
            },
          ),
        if (errorText != null && errorText!.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              errorText!,
              style: TextStyle(
                color: Theme.of(context).colorScheme.error,
                fontSize: 12,
              ),
            ),
          ),
      ],
    );
  }

  /// Stamps the child doctype onto an emitted row.
  ///
  /// A row leaving the sheet otherwise carries only its rendered docfields, so
  /// a consumer that needs to know which child doctype it belongs to has to
  /// infer it from the parent field's options. An explicit value already on the
  /// row wins and is never overwritten.
  Map<String, dynamic> _withDoctype(Map<String, dynamic> row) {
    final doctype = field.options;
    if (doctype == null || doctype.isEmpty) return row;
    if ((row['doctype']?.toString() ?? '').isNotEmpty) return row;
    return {...row, 'doctype': doctype};
  }

  /// Guidance to show above a row form, or null when the host supplies none.
  String? _noticeFor(Map<String, dynamic>? row) =>
      rowNoticeBuilder?.call(field.options ?? '', field.fieldname ?? '', row);

  /// Resolves everything one row needs to render in a single metadata read.
  Future<_RowDisplay> _rowDisplay(Map<String, dynamic> row, int index) async {
    DocTypeMeta? meta;
    try {
      meta = await getMeta?.call(field.options!);
    } catch (_) {
      meta = null;
    }
    final columns = childListViewFields(meta);
    if (columns.isNotEmpty) {
      return _RowDisplay(
        title: '',
        subtitle: '',
        cells: await resolveChildListViewCells(
          row,
          meta,
          columns,
          resolveLinkTitle,
        ),
      );
    }
    return _RowDisplay(
      title: await resolveChildRowTitle(row, meta, index, resolveLinkTitle),
      subtitle: _rowSubtitle(row),
      cells: const <MapEntry<String, String>>[],
    );
  }

  /// One label/value line per declared column.
  ///
  /// Both sides are bounded: a long label would otherwise wrap to three lines,
  /// and a Small Text value is unbounded — a ten-column child then eats a third
  /// of the screen per row.
  Widget _cellsColumn(List<MapEntry<String, String>> cells) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [
      for (final c in cells)
        Padding(
          padding: const EdgeInsets.only(bottom: 2),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 4,
                child: Text(
                  c.key,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    color: Color(0xFF6B7280),
                  ),
                ),
              ),
              Expanded(
                flex: 6,
                child: Text(
                  c.value,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
    ],
  );

  String _rowSubtitle(Map<String, dynamic> row) {
    final parts = <String>[];
    for (final k in ['amount', 'qty', 'rate']) {
      if (row[k] != null) parts.add('$k: ${row[k]}');
    }
    return parts.join(' | ');
  }

  Future<void> _showAddRowDialog(
    BuildContext context,
    List<dynamic> listValue,
  ) async {
    // The same `onChanged == null` guard the edit-row dialog has at
    // line 213. Without it, the add dialog appears successfully and then
    // crashes when invoking `onChanged!(newList)` after the user submits.
    if (getMeta == null ||
        field.options == null ||
        onChanged == null ||
        formBuilder == null) {
      return;
    }

    DocTypeMeta? childMeta;
    try {
      childMeta = await getMeta!(field.options!);
    } catch (e, st) {
      debugPrint(
        'ChildTableField._showAddRowDialog: getMeta(${field.options}) failed — $e\n$st',
      );
      if (context.mounted) {
        // Original called the bare `SnackBar(content: Text(...))` with no
        // backgroundColor — preserve that neutral styling explicitly.
        showStatusSnackBar(context, 'Error loading form: $e');
      }
      return;
    }
    if (!context.mounted) return;

    // Begin the row's creation capture HERE — the moment Add Row was tapped —
    // not when the row is submitted. The user then spends a few seconds filling
    // the row in, which is exactly the window the GPS read needs, so the wait
    // at submit below is almost always already satisfied.
    //
    // Known cost, accepted: a CANCELLED Add Row leaves this read running to its
    // own 15 s `timeLimit` with nobody awaiting it — one stray GPS session per
    // abandoned row. It is contained, not leaked: the read is wrapped in
    // `guarded()`, so a failure is swallowed rather than thrown into a dead
    // context, and the future is discarded when `pending` goes out of scope.
    // Cancelling it properly means adding a `cancel()` to the pending-capture
    // API, which is public surface for a bounded, silent cost — deliberately
    // not done here.
    final capture = creationCapture;
    final pending = (capture != null && declaresCreationMeta(childMeta))
        ? capture.begin()
        : null;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => _ChildTableSheet(
        notice: _noticeFor(null),
        title: 'Add ${field.options}',
        childMeta: childMeta!,
        initialData: null,
        isEdit: false,
        formBuilder: formBuilder!,
        onSubmit: (data) async {
          final row = pending == null
              ? data
              : stampCreationMeta(
                  meta: childMeta!,
                  data: data,
                  createdAt: formatFrappeDatetime(pending.startedAt),
                  latitudeLongitude: await pending.location(),
                );
          // `onChanged` FIRST, and unconditionally. The await above can take
          // up to `kCreationLocationSaveWait` waiting on a GPS fix, and the
          // sheet stays dismissible throughout — so a user who taps Save, sees
          // nothing happen and swipes the sheet away used to land here with
          // `ctx.mounted == false`, hit the early `return`, and lose the row
          // they had just filled in. Silently: no error, no row.
          //
          // `onChanged` belongs to the PARENT widget, not to this sheet's
          // context, so it is safe to call whether or not the sheet is still
          // up. Only `Navigator.pop` needs the guard.
          final newList = List<dynamic>.from(listValue)..add(_withDoctype(row));
          onChanged!(newList);
          if (ctx.mounted) Navigator.pop(ctx);
        },
        onRemove: null,
      ),
    );
  }

  /// Whether [_showRowDialog] would actually open a sheet for this field.
  ///
  /// Mirrors that method's own early-return guard so a tile is only given an
  /// `onTap` when tapping it can do something.
  bool _canOpenRowDialog(List<dynamic> listValue) {
    final isReadOnly = !enabled || field.readOnly || onChanged == null;
    return getMeta != null &&
        field.options != null &&
        formBuilder != null &&
        (onChanged != null || isReadOnly);
  }

  Future<void> _showRowDialog(
    BuildContext context,
    int index,
    List<dynamic> listValue,
    Map<String, dynamic> rowData, {
    bool isReadOnly = false,
  }) async {
    if (getMeta == null ||
        field.options == null ||
        (onChanged == null && !isReadOnly) ||
        formBuilder == null) {
      return;
    }

    DocTypeMeta? childMeta;
    try {
      childMeta = await getMeta!(field.options!);
    } catch (e, st) {
      debugPrint(
        'ChildTableField._showRowDialog: getMeta(${field.options}) failed — $e\n$st',
      );
      if (context.mounted) {
        // Original called the bare `SnackBar(content: Text(...))` with no
        // backgroundColor — preserve that neutral styling explicitly.
        showStatusSnackBar(context, 'Error loading form: $e');
      }
      return;
    }
    if (!context.mounted) return;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => _ChildTableSheet(
        notice: _noticeFor(rowData),
        title: isReadOnly ? 'View ${field.options}' : 'Edit ${field.options}',
        childMeta: childMeta!,
        initialData: rowData,
        isEdit: !isReadOnly,
        isReadOnly: isReadOnly,
        formBuilder: formBuilder!,
        onSubmit: isReadOnly
            ? (_) {}
            : (data) {
                Navigator.pop(ctx);
                final newList = List<dynamic>.from(listValue);
                newList[index] = _withDoctype(
                  preserveChildIdentity(rowData, data),
                );
                onChanged?.call(newList);
              },
        onRemove: isReadOnly || field.cannotDeleteRows
            ? null
            : () {
                Navigator.pop(ctx);
                final newList = List<dynamic>.from(listValue);
                newList.removeAt(index);
                onChanged?.call(newList);
              },
      ),
    );
  }
}

/// Content for child table add/edit modal bottom sheet with Save, Cancel, Remove.
class _ChildTableSheet extends StatefulWidget {
  const _ChildTableSheet({
    required this.title,
    required this.childMeta,
    required this.initialData,
    required this.isEdit,
    this.notice,
    this.isReadOnly = false,
    required this.formBuilder,
    required this.onSubmit,
    required this.onRemove,
  });

  final String title;
  final String? notice;
  final DocTypeMeta childMeta;
  final Map<String, dynamic>? initialData;
  final bool isEdit;
  final bool isReadOnly;
  final ChildTableFormBuilder formBuilder;
  final void Function(Map<String, dynamic>) onSubmit;
  final void Function()? onRemove;

  @override
  State<_ChildTableSheet> createState() => _ChildTableSheetState();
}

class _ChildTableSheetState extends State<_ChildTableSheet> {
  void Function()? _submitFn;

  /// True while the row form waits for a photo still uploading before it
  /// saves (reported through [FieldWorkWaitScope]).
  final ValueNotifier<bool> _waitingForFieldWork = ValueNotifier<bool>(false);

  @override
  void dispose() {
    _waitingForFieldWork.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final bottomInset = mq.viewInsets.bottom;
    // Cap the sheet at 85% of the screen, but never taller than the space
    // left once the on-screen keyboard is shown, so the focused field and
    // the Save/Cancel footer stay visible instead of hiding behind it.
    final maxHeight = mq.size.height * 0.85;
    final available = mq.size.height - bottomInset;
    final height = available < maxHeight ? available : maxHeight;
    final form = widget.formBuilder(
      widget.childMeta,
      widget.initialData,
      (data) => widget.onSubmit(data),
      registerSubmit: widget.isReadOnly
          ? null
          : (fn) {
              final wasUnregistered = _submitFn == null;
              _submitFn = fn;
              // Rebuild ONLY on the unregistered -> registered transition,
              // which is the single moment the action button has to flip from
              // disabled to enabled.
              //
              // Rebuilding on every registration is an unbounded frame loop:
              // the host calls registerSubmit from inside its own build, so
              // setState re-enters formBuilder, which registers again, which
              // schedules another setState. The sheet never settles —
              // pumpAndSettle hangs in tests and the render loop never idles
              // on device.
              if (!wasUnregistered) return;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) setState(() {});
              });
            },
      readOnly: widget.isReadOnly,
    );
    return Padding(
      // Lift the sheet above the keyboard (viewInsets grows with it).
      padding: EdgeInsets.only(bottom: bottomInset),
      child: SizedBox(
        height: height,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      widget.title,
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            if ((widget.notice ?? '').trim().isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.secondaryContainer,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    widget.notice!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onSecondaryContainer,
                    ),
                  ),
                ),
              ),
            Expanded(
              // Belt and braces for read-only. `readOnly: true` is passed to
              // the host's builder below, but the typedef cannot force a host
              // to honour it — the minimal migration for the new parameter is
              // to declare it and ignore it, which renders a fully editable
              // form with a Close button. The user types, closes, and the
              // edits vanish with nothing saying they were never kept.
              // AbsorbPointer makes the subtree inert regardless, the same
              // way `LocationRequiredBarrier` does in this release.
              //
              // It also stops scrolling and opening a file, so it is left off
              // for the SDK's own form, which does honour `readOnly`.
              child: AbsorbPointer(
                absorbing:
                    widget.isReadOnly &&
                    !(form is FrappeFormBuilder && form.readOnly),
                child: FieldWorkWaitScope(
                  waiting: _waitingForFieldWork,
                  child: form,
                ),
              ),
            ),
            const Divider(height: 1),
            SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                child: Row(
                  children: [
                    if (widget.isEdit &&
                        widget.onRemove != null &&
                        !widget.isReadOnly)
                      TextButton.icon(
                        onPressed: () => widget.onRemove!(),
                        icon: const Icon(Icons.delete_outline, size: 20),
                        label: const Text('Remove'),
                        style: TextButton.styleFrom(
                          foregroundColor: Colors.red,
                        ),
                      ),
                    if (widget.isEdit &&
                        widget.onRemove != null &&
                        !widget.isReadOnly)
                      const SizedBox(width: 8),
                    const Spacer(),
                    if (widget.isReadOnly)
                      TextButton(
                        onPressed: () => Navigator.pop(context),
                        child: const Text('Close'),
                      )
                    else ...[
                      TextButton(
                        onPressed: () => Navigator.pop(context),
                        child: const Text('Cancel'),
                      ),
                      const SizedBox(width: 8),
                      ValueListenableBuilder<bool>(
                        valueListenable: _waitingForFieldWork,
                        builder: (context, waiting, _) {
                          // Off, with a spinner, until the form registers its
                          // submit and while it waits for a photo to upload.
                          final ready = _submitFn != null && !waiting;
                          return FilledButton.icon(
                            onPressed: ready ? () => _submitFn!() : null,
                            icon: ready
                                ? const Icon(Icons.check, size: 20)
                                : const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      valueColor: AlwaysStoppedAnimation<Color>(
                                        Colors.white,
                                      ),
                                    ),
                                  ),
                            label: const Text('Save'),
                          );
                        },
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// What one child row renders: either a set of declared grid cells, or a
/// title/subtitle pair when the child doctype declares no columns.
class _RowDisplay {
  const _RowDisplay({
    required this.title,
    required this.subtitle,
    required this.cells,
  });

  final String title;
  final String subtitle;
  final List<MapEntry<String, String>> cells;
}

/// Resolves and renders ONE child row's display, memoising the result.
///
/// The resolution used to be started inside `ListView.builder`'s `itemBuilder`
/// as `future: _rowDisplay(row, index)`. That creates a NEW future on every
/// rebuild of the parent form — so a keystroke in an unrelated field cost, per
/// row, one `getMeta()` plus one title lookup per Link column (a 30-row grid
/// with 4 Link columns = 120 lookups per keystroke). It was visible as well as
/// slow: each new future starts with `snapshot.data == null`, so the whole grid
/// blanked to "…" and repainted every time.
///
/// Holding the future in State fixes both. [didUpdateWidget] re-resolves only
/// when this row's own content actually changed, so an edit still refreshes
/// while an unrelated rebuild reuses the completed result. Per-row state rather
/// than one cache on the grid: `ListView.builder` already gives each row its
/// own Element, so invalidation follows the row instead of needing a keyed map
/// that something has to remember to evict.
class _RowTitle extends StatefulWidget {
  const _RowTitle({
    required this.row,
    required this.index,
    required this.resolve,
    required this.cellsColumn,
  });

  final Map<String, dynamic> row;
  final int index;
  final Future<_RowDisplay> Function(Map<String, dynamic>, int) resolve;
  final Widget Function(List<MapEntry<String, String>>) cellsColumn;

  @override
  State<_RowTitle> createState() => _RowTitleState();
}

class _RowTitleState extends State<_RowTitle> {
  late Future<_RowDisplay> _future;

  @override
  void initState() {
    super.initState();
    _future = widget.resolve(widget.row, widget.index);
  }

  @override
  void didUpdateWidget(covariant _RowTitle old) {
    super.didUpdateWidget(old);
    // `mapEquals` and not identity: a rebuild commonly hands over a fresh map
    // with identical contents, and re-resolving that is the whole problem.
    if (old.index != widget.index || !mapEquals(old.row, widget.row)) {
      _future = widget.resolve(widget.row, widget.index);
    }
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<_RowDisplay>(
      future: _future,
      builder: (context, snap) {
        final d = snap.data;
        if (d == null) return const Text('…');
        if (d.cells.isNotEmpty) return widget.cellsColumn(d.cells);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(d.title),
            if (d.subtitle.isNotEmpty)
              Text(d.subtitle, style: Theme.of(context).textTheme.bodySmall),
          ],
        );
      },
    );
  }
}
