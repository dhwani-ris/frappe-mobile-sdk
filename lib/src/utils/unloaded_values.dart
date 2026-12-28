import '../database/field_type_mapping.dart';
import '../models/doc_type_meta.dart';

/// Whether [value] is what a form holds for a field that has no value: null,
/// `''`, an unticked Check, or an empty table.
bool isBlankFieldValue(String? fieldtype, Object? value) =>
    value == null ||
    value == '' ||
    (value is List && value.isEmpty) ||
    (fieldtype == 'Check' && (value == 0 || value == false));

/// Removes the blanks of [values] that [loaded] has no value for either.
///
/// A saved document can lack a value the server has: a field added after the
/// document was downloaded, or one the server did not return. The form shows it
/// empty. Sent back, that blank would clear the server's value, and an empty
/// table would delete every row, although the user changed nothing.
///
/// Only for an update: Frappe keeps what an update leaves out.
void dropBlanksNotLoaded(
  Map<String, Object?> values, {
  required Map<String, Object?> loaded,
  required DocTypeMeta meta,
}) {
  for (final f in meta.fields) {
    final name = f.fieldname;
    if (name == null || !values.containsKey(name)) continue;
    if (!isBlankFieldValue(f.fieldtype, values[name])) continue;
    final had = loaded[name];
    if (isChildTableFieldType(f.fieldtype)) {
      if (had is! List || had.isEmpty) values.remove(name);
    } else if (had == null || had == '') {
      values.remove(name);
    }
  }
}

/// [dropBlanksNotLoaded] against a stored merge base. The base lists a table
/// only when it was empty; for one it does not list, the rows must go, or
/// removing them on the device would never reach the server.
void dropBlanksNotInBase(
  Map<String, Object?> values, {
  required Map<String, Object?> base,
  required DocTypeMeta meta,
}) => dropBlanksNotLoaded(
  values,
  loaded: {
    for (final f in meta.fields)
      if (f.fieldname != null && isChildTableFieldType(f.fieldtype))
        f.fieldname!: const [null],
    ...base,
  },
  meta: meta,
);
