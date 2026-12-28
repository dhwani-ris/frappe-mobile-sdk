import 'dart:convert';

import '../database/field_type_mapping.dart' show isChildTableFieldType;
import '../database/schema/system_columns.dart' show nestedSetFieldNames;
import '../models/doc_type_meta.dart';
import '../sync/three_way_merge.dart';
import 'unloaded_values.dart';

/// A copy of form values that keeps them as they are now: a form can change its
/// child rows in place.
Map<String, dynamic> copyOfValues(Map<String, Object?> values) => {
  for (final e in values.entries) e.key: _copy(e.value),
};

Object? _copy(Object? value) => switch (value) {
  final Map<Object?, Object?> m => copyOfValues({
    for (final e in m.entries) '${e.key}': e.value,
  }),
  final List<Object?> l => [for (final v in l) _copy(v)],
  _ => value,
};

/// [values] with child rows of its own, so that a form can change them
/// ([nameSavedRows]) and the host's document stays as it is.
///
/// A list keeps its type as far as an app can rely on it: a handler may cast
/// one to `List<Map<String, dynamic>>`.
Map<String, dynamic> withOwnRows(Map<String, dynamic> values) => {
  for (final e in values.entries)
    e.key: switch (e.value) {
      final List<Map<String, dynamic>> rows => [
        for (final row in rows) {...row},
      ],
      final List<Object?> list when list.any((v) => v is Map) => [
        for (final v in list) v is Map<String, dynamic> ? {...v} : v,
      ],
      final Object? value => value,
    },
};

/// Gives the child rows in [payload] the names that the server gave them in
/// [saved].
///
/// The form holds the same rows, so its next save updates them. Sent without a
/// name, they would be new rows to the server, which would drop the stored ones.
void nameSavedRows(
  Map<String, Object?> payload, {
  required Map<String, Object?> saved,
  required DocTypeMeta meta,
}) {
  for (final f in meta.fields) {
    if (!isChildTableFieldType(f.fieldtype)) continue;
    final sent = payload[f.fieldname];
    final stored = saved[f.fieldname];
    if (sent is! List || stored is! List) continue;
    if (sent.length != stored.length) continue;
    // A row that the server has filled in further is still that row, unless the
    // server has sorted the table: then another row differs too.
    final sameOrder = [
      for (var i = 0; i < sent.length; i++) _mayBeSame(sent[i], stored[i]),
    ].every((same) => same);
    for (var i = 0; i < sent.length; i++) {
      final row = sent[i];
      final there = stored[i];
      if (row is! Map || there is! Map) continue;
      if (!isBlankFieldValue(null, row['name'])) continue;
      if (!sameOrder && !CreateAttempts._isOnServer(row, there)) continue;
      try {
        row['name'] = there['name'];
      } on UnsupportedError {
        // A constant row from an app's handler stays as it is.
      }
    }
  }
}

/// Whether [there] can be the stored [row]: no value that the user entered is
/// another one there.
bool _mayBeSame(Object? row, Object? there) {
  if (row is! Map || there is! Map) return false;
  final name = row['name'];
  if (!isBlankFieldValue(null, name) && name != there['name']) return false;
  return CreateAttempts._isOnServer({
    for (final e in row.entries)
      if (!isBlankFieldValue('Check', e.value)) e.key: e.value,
  }, there);
}

/// What a form has sent of one new document.
///
/// A create can reach the server although its reply does not. The next try is
/// then answered with the document that exists (`isResolvedExisting`), which
/// lacks what the user changed in between. [editsOf] finds those changes.
class CreateAttempts {
  /// [stored] is the device's copy of a document that may have been sent before
  /// this form was opened. Null for one that this form started.
  CreateAttempts({Map<String, Object?>? stored}) : _knowsAll = stored == null {
    if (stored != null) _addHeld(stored);
  }

  /// Whether [_sent] speaks for every version the server may have.
  final bool _knowsAll;

  /// The values that were the same in every try, null before the first one.
  Map<String, Object?>? _sent;

  /// A value for each field that any version had one for.
  final Map<String, Object?> _held = {};

  void _addHeld(Map<String, Object?> values) {
    for (final e in values.entries) {
      if (!isBlankFieldValue(null, e.value)) _held[e.key] = e.value;
    }
  }

  /// Records that the server may have [payload], or a change that led to it.
  void add(Map<String, Object?> payload) {
    final copy = copyOfValues(payload);
    final before = _sent;
    _sent = before == null
        ? copy
        : {
            for (final e in before.entries)
              if (copy.containsKey(e.key) &&
                  ThreeWayMerge.deepEquals(copy[e.key], e.value))
                e.key: e.value,
          };
    _addHeld(copy);
  }

  /// The values of [payload] that [existing], the server's document, still
  /// needs. Leaves out what the user did not touch, so that a value the server
  /// has set itself is kept, and what the server has already: a user may be
  /// allowed to create a document but not to change it.
  Map<String, Object?> editsOf(
    Map<String, Object?> payload, {
    required Map<String, Object?> existing,
    required DocTypeMeta meta,
  }) {
    final sent = _sent;
    // Nothing was sent before, so it was this try that created it.
    if (_knowsAll && sent == null) return const {};
    final ours = {...payload};
    dropBlanksNotLoaded(ours, loaded: _held, meta: meta);
    return {
      for (final f in meta.fields)
        if (f.fieldname case final name? when f.isDataField && !f.isVirtual)
          if (ours.containsKey(name) &&
              !(meta.isTree && nestedSetFieldNames.contains(name)) &&
              !(_knowsAll &&
                  sent!.containsKey(name) &&
                  ThreeWayMerge.deepEquals(sent[name], ours[name])) &&
              !_isOnServer(ours[name], existing[name]))
            name: ours[name],
    };
  }

  /// Whether the server stored [ours] as [theirs]. Frappe returns numbers for
  /// number fields and 0 for an empty one, and adds its own keys to a row.
  static bool _isOnServer(Object? ours, Object? theirs) {
    if (ours is List || theirs is List) {
      final a = ours is List ? ours : const <Object?>[];
      final b = theirs is List ? theirs : const <Object?>[];
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_isOnServer(a[i], b[i])) return false;
      }
      return true;
    }
    if (ours is Map && theirs is Map) {
      return ours.entries.every(
        (e) =>
            _rowKeys.contains(e.key) ||
            !theirs.containsKey(e.key) ||
            _isOnServer(e.value, theirs[e.key]),
      );
    }
    final a = _text(ours);
    final b = _text(theirs);
    if (a == b) return true;
    if (theirs is num) {
      final n = a.isEmpty ? 0 : num.tryParse(a);
      return n != null && (n - theirs).abs() < 1e-9;
    }
    if (_isoDate.hasMatch(a) && _isoDate.hasMatch(b)) {
      final x = DateTime.tryParse(a);
      final y = DateTime.tryParse(b);
      return x != null && y != null && x.isAtSameMomentAs(y);
    }
    return false;
  }

  static final _isoDate = RegExp(r'^\d{4}-\d{2}-\d{2}');

  static String _text(Object? v) => switch (v) {
    null => '',
    true => '1',
    false => '0',
    final Map<Object?, Object?> m => jsonEncode(m),
    _ => '$v'.trim(),
  };

  /// Keys of a child row that hold no value a user entered.
  static const _rowKeys = {
    'name',
    'server_name',
    'doctype',
    'parent',
    'parenttype',
    'parentfield',
    'idx',
    'owner',
    'creation',
    'modified',
    'modified_by',
    'docstatus',
  };
}
