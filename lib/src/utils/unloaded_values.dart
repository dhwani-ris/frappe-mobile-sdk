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
    if (f.fieldtype == 'Table' || f.fieldtype == 'Table MultiSelect') {
      if (had is! List || had.isEmpty) values.remove(name);
    } else if (had == null || had == '') {
      values.remove(name);
    }
  }
}
