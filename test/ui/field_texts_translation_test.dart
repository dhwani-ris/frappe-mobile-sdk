import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/frappe_mobile_sdk.dart';

/// The words a field adds itself, in the app's language.
void main() {
  setUp(
    () => FrappeTranslations.setDelegate((source, [args]) {
      var text = '<$source>';
      for (final (i, arg) in (args ?? const []).indexed) {
        text = text.replaceAll('{$i}', '$arg');
      }
      return text;
    }),
  );
  tearDown(
    () => FrappeTranslations.setDelegate((source, [args]) {
      var text = source;
      for (final (i, arg) in (args ?? const []).indexed) {
        text = text.replaceAll('{$i}', '$arg');
      }
      return text;
    }),
  );

  testWidgets('photo, date and choice fields', (tester) async {
    tester.view.physicalSize = const Size(1000, 3000);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: FrappeFormBuilder(
            style: const FrappeFormStyle(),
            meta: DocTypeMeta(
              name: 'Visit',
              fields: [
                DocField(
                  fieldname: 'photo',
                  fieldtype: 'Attach Image',
                  label: 'Photo',
                ),
                DocField(fieldname: 'day', fieldtype: 'Date', label: 'Day'),
                DocField(
                  fieldname: 'kind',
                  fieldtype: 'Select',
                  label: 'Kind',
                  options: '\nA\nB',
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('<Gallery>'), findsOneWidget);
    expect(find.text('<Camera>'), findsOneWidget);
    expect(find.text('<Select date>'), findsOneWidget);
    expect(find.text('<Select Kind>'), findsWidgets);
  });
}
