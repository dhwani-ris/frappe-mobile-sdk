import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/models/doc_field.dart';
import 'package:frappe_mobile_sdk/src/models/doc_type_meta.dart';
import 'package:frappe_mobile_sdk/src/utils/create_attempts.dart';

void main() {
  final meta = DocTypeMeta(
    name: 'Visit',
    fields: [
      DocField(fieldname: 'title', fieldtype: 'Data'),
      DocField(fieldname: 'status', fieldtype: 'Data'),
      DocField(fieldname: 'visits', fieldtype: 'Int'),
      DocField(fieldname: 'amount', fieldtype: 'Float'),
      DocField(fieldname: 'active', fieldtype: 'Check'),
      DocField(fieldname: 'at', fieldtype: 'Datetime'),
      DocField(fieldname: 'total', fieldtype: 'Int', isVirtual: true),
      DocField(fieldname: 'rows', fieldtype: 'Table', options: 'Visit Row'),
    ],
  );

  group('a document this form started', () {
    test('has no edits when this try created it, whatever the server made of '
        'the values', () {
      final edits = CreateAttempts().editsOf(
        const {'title': 'a'},
        existing: const {'title': 'A'},
        meta: meta,
      );
      expect(edits, isEmpty);
    });

    test('has the values changed since the first try, and not those the '
        'server has set', () {
      final attempts = CreateAttempts()
        ..add(const {'title': 'a', 'status': 'New', 'visits': 1});
      final edits = attempts.editsOf(
        const {'title': 'b', 'status': 'New', 'visits': ''},
        existing: const {'title': 'a', 'status': 'Open', 'visits': 1},
        meta: meta,
      );
      expect(edits, {'title': 'b', 'visits': ''});
    });

    test('has a value that differs between tries, because either can be on '
        'the server', () {
      final attempts = CreateAttempts()
        ..add(const {'title': 'a'})
        ..add(const {'title': 'b'});
      expect(
        attempts.editsOf(
          const {'title': 'b'},
          existing: const {'title': 'a'},
          meta: meta,
        ),
        {'title': 'b'},
      );
    });

    test('has a row that the form changed in place', () {
      final rows = [
        {'item': 'one'},
      ];
      final attempts = CreateAttempts()..add({'rows': rows});
      rows.first['item'] = 'two';
      expect(
        attempts
            .editsOf(
              {'rows': rows},
              existing: const {
                'rows': [
                  {'name': 'r1', 'item': 'one'},
                ],
              },
              meta: meta,
            )
            .keys,
        ['rows'],
      );
    });
  });

  group('a record from the device', () {
    Map<String, Object?> edits(
      Map<String, Object?> payload,
      Map<String, Object?> existing, {
      Map<String, Object?> stored = const {},
    }) => CreateAttempts(
      stored: stored,
    ).editsOf(payload, existing: existing, meta: meta);

    test('sends what differs, except a blank it never had a value for', () {
      expect(
        edits(
          const {'title': 'b', 'status': null},
          const {'title': 'a', 'status': 'Open'},
        ),
        {'title': 'b'},
      );
      expect(
        edits(
          const {'status': ''},
          const {'status': 'Open'},
          stored: const {'status': 'Open'},
        ),
        {'status': ''},
      );
    });

    // Sent anyway, they would make a save fail for a user who may create but
    // not change.
    for (final (what, ours, theirs) in <(String, Object?, Object?)>[
      ('visits', '', 0),
      ('visits', '3', 3),
      ('amount', 1.5, 1.500000000),
      ('active', true, 1),
      ('active', false, 0),
      ('at', '2026-01-01 10:00:00', '2026-01-01 10:00:00.000000'),
      ('title', ' a ', 'a'),
      ('total', 1, 5),
      (
        'rows',
        [
          {'item': 'one', 'qty': '', 'idx': 0, 'item__is_local': 0},
        ],
        [
          {'name': 'r1', 'item': 'one', 'qty': 0, 'idx': 1, 'owner': 'x'},
        ],
      ),
    ]) {
      test('$what: $ours is on the server as $theirs', () {
        expect(edits({what: ours}, {what: theirs}), isEmpty);
      });
    }

    for (final (what, ours, theirs) in <(String, Object?, Object?)>[
      ('title', '7', '07'),
      ('visits', 0, 3),
      ('at', '2026-01-01 10:00:01', '2026-01-01 10:00:00'),
      (
        'rows',
        [
          {'item': 'one'},
        ],
        const <Object?>[],
      ),
      (
        'rows',
        [
          {'item': 'two'},
        ],
        [
          {'name': 'r1', 'item': 'one'},
        ],
      ),
    ]) {
      test('$what: $ours is not on the server as $theirs', () {
        expect(edits({what: ours}, {what: theirs}), {what: ours});
      });
    }
  });
  test('a form gets rows of its own, which an app can cast as before', () {
    final typed = <String, dynamic>{
      'rows': <Map<String, dynamic>>[
        {'item': 'one'},
      ],
      'decoded': <dynamic>[
        {'item': 'one'},
      ],
      'picked': <String>['a'],
      'title': 't',
    };
    final own = withOwnRows(typed);
    expect(own, typed);
    for (final key in ['rows', 'decoded']) {
      ((own[key] as List).single as Map)['name'] = 'r1';
      expect((typed[key] as List).single, {'item': 'one'});
    }
    expect(own['rows'], isA<List<Map<String, dynamic>>>());
    expect(own['picked'], isA<List<String>>());
  });

  group('the server names of saved rows', () {
    List<Object?> names(List<Map<String, Object?>> sent, List<Object?> stored) {
      final payload = <String, Object?>{'rows': sent};
      nameSavedRows(payload, saved: {'rows': stored}, meta: meta);
      return [for (final r in payload['rows'] as List) (r as Map)['name']];
    }

    test('go to the rows, also when the server has filled them in', () {
      expect(
        names(
          [
            {'item': 'one', 'amount': null},
            {'item': 'two', 'amount': 0},
          ],
          const [
            {'name': 'r1', 'item': 'one', 'amount': 200},
            {'name': 'r2', 'item': 'two', 'amount': 300},
          ],
        ),
        ['r1', 'r2'],
      );
    });

    test('never go to another row when the server has sorted them', () {
      // The first one alone could be either.
      expect(
        names(
          [
            {'item': 'one', 'amount': null},
            {'item': 'one', 'amount': 5},
          ],
          const [
            {'name': 'r2', 'item': 'one', 'amount': 5},
            {'name': 'r1', 'item': 'one', 'amount': 0},
          ],
        ),
        [null, null],
      );
    });

    test('are left alone when a row has another one already', () {
      expect(
        names(
          [
            {'name': 'r1', 'item': 'one'},
            {'item': 'one', 'amount': null},
          ],
          const [
            {'name': 'r2', 'item': 'one', 'amount': 5},
            {'name': 'r1', 'item': 'one', 'amount': 5},
          ],
        ),
        ['r1', null],
      );
    });

    test('are left out when the server has added or dropped a row', () {
      expect(
        names(
          [
            {'item': 'one'},
          ],
          const [
            {'name': 'r1', 'item': 'one'},
            {'name': 'r2', 'item': 'two'},
          ],
        ),
        [null],
      );
    });
  });
}
