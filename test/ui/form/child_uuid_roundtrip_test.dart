import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/ui/widgets/fields/child_table_field.dart';

// Task 1 (de-risk): editing a child row through the child-table sheet must not
// drop the row's local identity columns. The child FormController seeds
// _rawValues only for docfields (form_controller.dart:64), and buildSubmitData
// emits only _rawValues — so `mobile_uuid` (not a docfield) is dropped from the
// edited row unless it is explicitly preserved. `preserveChildIdentity` carries
// the identity columns from the pre-edit row onto the submitted row.
void main() {
  group('preserveChildIdentity', () {
    test('carries mobile_uuid from original when submitted lacks it', () {
      final original = {'mobile_uuid': 'CHILD-UUID-1', 'label': 'old'};
      final submitted = {'label': 'new'}; // child form dropped mobile_uuid

      final result = preserveChildIdentity(original, submitted);

      expect(result['mobile_uuid'], 'CHILD-UUID-1');
      expect(result['label'], 'new'); // edit preserved
    });

    test('carries server name too', () {
      final original = {
        'mobile_uuid': 'C1',
        'name': 'CHILD-0001',
        'label': 'x',
      };
      final submitted = {'label': 'x'};

      final result = preserveChildIdentity(original, submitted);

      expect(result['mobile_uuid'], 'C1');
      expect(result['name'], 'CHILD-0001');
    });

    test('does not overwrite an identity value the submit already has', () {
      final original = {'mobile_uuid': 'OLD'};
      final submitted = {'mobile_uuid': 'NEW', 'label': 'x'};

      final result = preserveChildIdentity(original, submitted);

      expect(result['mobile_uuid'], 'NEW');
    });

    test('keeps the values the row form did not submit (#166)', () {
      final result = preserveChildIdentity(
        {'mobile_uuid': 'C1', 'label': 'old', 'hidden_code': 'H-7', 'idx': 2},
        {'label': ''},
      );

      expect(result['hidden_code'], 'H-7');
      expect(result['idx'], 2);
      expect(result['label'], '', reason: 'the user cleared this one');
    });

    test('a local-link flag stays only while its link is unchanged', () {
      const original = {
        'customer': 'uuid-1',
        'customer__is_local': 1,
        'item': 'uuid-2',
        'item__is_local': 1,
      };

      final result = preserveChildIdentity(original, {
        'customer': 'CUST-9',
        'item': 'uuid-2',
      });

      expect(result.containsKey('customer__is_local'), isFalse);
      expect(result['item__is_local'], 1);
    });

    test('new row (no original identity) stays clean', () {
      final original = <String, dynamic>{};
      final submitted = {'label': 'brand new'};

      final result = preserveChildIdentity(original, submitted);

      expect(result.containsKey('mobile_uuid'), isFalse);
      expect(result['label'], 'brand new');
    });
  });
}
