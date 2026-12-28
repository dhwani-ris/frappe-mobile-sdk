import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/frappe_mobile_sdk.dart';

/// #192: a read-only row must still scroll and open its files.
void main() {
  final childMeta = DocTypeMeta(
    name: 'Visit Row',
    isTable: true,
    fields: [
      for (var i = 0; i < 25; i++)
        DocField(fieldname: 'f$i', fieldtype: 'Data', label: 'Field $i'),
    ],
  );
  final meta = DocTypeMeta(
    name: 'Visit',
    fields: [
      DocField(
        fieldname: 'rows',
        fieldtype: 'Table',
        label: 'Rows',
        options: 'Visit Row',
      ),
    ],
  );

  for (final mode in FormBuilderMode.values) {
    testWidgets('${mode.name}: a read-only row scrolls and stays read-only', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FrappeFormBuilder(
              mode: mode,
              meta: meta,
              readOnly: true,
              initialData: const {
                'rows': [
                  {'f0': 'first value'},
                ],
              },
              getMeta: (_) async => childMeta,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(ListTile).first);
      await tester.pumpAndSettle();

      final first = find.text('first value').last;
      final before = tester.getTopLeft(first).dy;
      await tester.dragFrom(
        tester.getCenter(find.byType(BottomSheet)),
        const Offset(0, -200),
      );
      await tester.pump();
      final after = first.evaluate().isEmpty
          ? double.negativeInfinity
          : tester.getTopLeft(first).dy;
      expect(after, lessThan(before));

      for (final field in tester.widgetList<EditableText>(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.byType(EditableText),
        ),
      )) {
        expect(field.readOnly, isTrue);
      }
    });
  }

  testWidgets("an app's own row form that ignores readOnly takes no input", (
    tester,
  ) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChildTableField(
            field: meta.fields.single,
            value: const [
              {'f0': 'first value'},
            ],
            enabled: false,
            getMeta: (_) async => childMeta,
            formBuilder: (_, _, _, {registerSubmit, readOnly = false}) =>
                TextButton(onPressed: () => taps++, child: const Text('Edit')),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(ListTile).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit'), warnIfMissed: false);
    expect(taps, 0);
  });
}
