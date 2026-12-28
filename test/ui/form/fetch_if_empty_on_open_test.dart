import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/models/doc_type_meta.dart';
import 'package:frappe_mobile_sdk/src/ui/form/form_controller.dart';
import 'package:frappe_mobile_sdk/src/ui/widgets/form_builder.dart';

/// `fetch_if_empty` keeps what a user entered over the fetched value. Desk
/// fetches only when the Link changes, and on save the server fetches such a
/// field only while it is empty (`Document.get_invalid_links`). Opening a
/// saved record used to fetch it again and replace the stored value.
void main() {
  final meta = DocTypeMeta.fromJson(const {
    'name': 'Order',
    'fields': [
      {'fieldname': 'customer', 'fieldtype': 'Link', 'options': 'Customer'},
      {
        'fieldname': 'phone',
        'fieldtype': 'Data',
        'fetch_from': 'customer.phone',
        'fetch_if_empty': 1,
      },
      {
        'fieldname': 'days',
        'fieldtype': 'Int',
        'fetch_from': 'customer.days',
        'fetch_if_empty': 1,
      },
      {
        'fieldname': 'region',
        'fieldtype': 'Data',
        'fetch_from': 'customer.region',
      },
    ],
  });

  const fetched = {'phone': '111', 'days': 30, 'region': 'North'};

  for (final mode in FormBuilderMode.values) {
    group('$mode', () {
      late Map<String, dynamic> saved;
      late void Function() submit;

      Future<Map<String, dynamic>> open(
        WidgetTester tester,
        Map<String, dynamic> record,
      ) async {
        saved = {};
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: FrappeFormBuilder(
                meta: meta,
                mode: mode,
                initialData: record,
                fetchLinkedDocument: (_, _) async => fetched,
                registerSubmit: (s) => submit = s,
                onSubmit: (data) => saved = data,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        submit();
        await tester.pumpAndSettle();
        return saved;
      }

      testWidgets('a stored value stays when the record is opened', (
        tester,
      ) async {
        final data = await open(tester, const {
          'name': 'ORD-1',
          'customer': 'CUST-1',
          'phone': '999',
          'days': 7,
          'region': 'South',
        });
        expect(data['phone'], '999');
        expect('${data['days']}', '7');
        // Without the flag the server fetches on every save as well.
        expect(data['region'], 'North');
      });

      testWidgets('a stored value stays behind a Link that is fetched itself', (
        tester,
      ) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: FrappeFormBuilder(
                meta: DocTypeMeta.fromJson(const {
                  'name': 'Order',
                  'fields': [
                    {
                      'fieldname': 'customer',
                      'fieldtype': 'Link',
                      'options': 'Customer',
                    },
                    {
                      'fieldname': 'territory',
                      'fieldtype': 'Link',
                      'options': 'Territory',
                      'fetch_from': 'customer.territory',
                    },
                    {
                      'fieldname': 'manager',
                      'fieldtype': 'Data',
                      'fetch_from': 'territory.manager',
                      'fetch_if_empty': 1,
                    },
                  ],
                }),
                mode: mode,
                initialData: const {
                  'name': 'ORD-1',
                  'customer': 'CUST-1',
                  'territory': 'Old',
                  'manager': 'typed by the user',
                },
                fetchLinkedDocument: (doctype, _) async => doctype == 'Customer'
                    ? {'territory': 'New'}
                    : {'manager': 'from the master'},
                registerSubmit: (s) => submit = s,
                onSubmit: (data) => saved = data,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        submit();
        await tester.pumpAndSettle();
        expect(saved['territory'], 'New');
        expect(saved['manager'], 'typed by the user');
      });

      testWidgets('an empty one is filled, and 0 in a number field is empty', (
        tester,
      ) async {
        final data = await open(tester, const {
          'customer': 'CUST-1',
          'phone': '',
          'days': 0,
        });
        expect(data['phone'], '111');
        expect('${data['days']}', '30');
      });

      testWidgets('choosing another Link replaces the value', (tester) async {
        await open(tester, const {'customer': 'CUST-1', 'phone': '999'});
        await tester.enterText(
          find.byKey(const ValueKey('link_text_customer')),
          'CUST-2',
        );
        await tester.pumpAndSettle();
        submit();
        await tester.pumpAndSettle();
        expect(saved['customer'], 'CUST-2');
        expect(saved['phone'], '111');
      });
    });
  }

  testWidgets('choosing another Link still replaces the value', (tester) async {
    final controller = FormController(
      meta: meta,
      initialData: const {'customer': 'CUST-1', 'phone': '999'},
    )..fetchLinkedDocument = (_, _) async => fetched;
    controller.setValue('customer', 'CUST-2', source: ChangeSource.user);
    await tester.pump();
    expect(controller.getValue('phone'), '111');
    controller.dispose();
  });
}
