// SPEC-0030 E1: the pre-retry lookup the push engine runs before re-POSTing
// an INSERT. It must (a) scope to the signed-in user so it never adopts
// someone else's record, (b) return the full doc so the write-back gets
// `modified` and child rows, and (c) let a network failure surface instead of
// reading it as "not there", which would send the blind repeat POST.
import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/api/exceptions.dart';
import 'package:frappe_mobile_sdk/src/sdk/frappe_sdk.dart';
import 'package:frappe_mobile_sdk/src/services/sync_engine_builder.dart';

void main() {
  group('lookupServerDocByUuid', () {
    test('SDK_LOOKUP_FILTERS_OWNER: filters mobile_uuid AND owner, oldest '
        'first, then returns the full doc', () async {
      List<List<dynamic>>? sentFilters;
      String? sentOrder;
      String? fetchedName;
      final doc = await lookupServerDocByUuid(
        doctype: 'Scheme Application',
        mobileUuid: 'u-1',
        owner: 'surveyor@swasti.local',
        list: (doctype, {filters, orderBy}) async {
          sentFilters = filters;
          sentOrder = orderBy;
          return [
            {'name': 'SA-1'},
          ];
        },
        getByName: (doctype, name) async {
          fetchedName = name;
          return {'name': name, 'modified': '2026-11-29 10:00:00', 'items': []};
        },
      );
      expect(sentFilters, [
        ['mobile_uuid', '=', 'u-1'],
        ['owner', '=', 'surveyor@swasti.local'],
      ]);
      expect(sentOrder, 'creation asc');
      expect(fetchedName, 'SA-1');
      expect(doc!['modified'], '2026-11-29 10:00:00');
    });

    test('no known user → mobile_uuid filter only', () async {
      List<List<dynamic>>? sentFilters;
      await lookupServerDocByUuid(
        doctype: 'X',
        mobileUuid: 'u-1',
        owner: null,
        list: (doctype, {filters, orderBy}) async {
          sentFilters = filters;
          return const [];
        },
        getByName: (doctype, name) async => throw StateError('not expected'),
      );
      expect(sentFilters, [
        ['mobile_uuid', '=', 'u-1'],
      ]);
    });

    test('nothing on the server → null', () async {
      final doc = await lookupServerDocByUuid(
        doctype: 'X',
        mobileUuid: 'u-1',
        owner: 'a@b',
        list: (doctype, {filters, orderBy}) async => const [],
        getByName: (doctype, name) async => throw StateError('not expected'),
      );
      expect(doc, isNull);
    });

    test('a network failure propagates (never read as "not there")', () async {
      expect(
        () => lookupServerDocByUuid(
          doctype: 'X',
          mobileUuid: 'u-1',
          owner: 'a@b',
          list: (doctype, {filters, orderBy}) async =>
              throw NetworkException('Request timed out'),
          getByName: (doctype, name) async => const {},
        ),
        throwsA(isA<NetworkException>()),
      );
    });

    test('v1.1 M4: a 5xx propagates like a network failure', () async {
      for (final code in [502, 503, 504]) {
        expect(
          () => lookupServerDocByUuid(
            doctype: 'X',
            mobileUuid: 'u-1',
            owner: 'a@b',
            list: (doctype, {filters, orderBy}) async =>
                throw ApiException('Gateway', code),
            getByName: (doctype, name) async => const {},
          ),
          throwsA(isA<ApiException>()),
          reason: 'status $code',
        );
      }
    });

    test('any other failure reads as "not found" (POST proceeds)', () async {
      final doc = await lookupServerDocByUuid(
        doctype: 'X',
        mobileUuid: 'u-1',
        owner: 'a@b',
        list: (doctype, {filters, orderBy}) async =>
            throw ApiException('Field not permitted in query', 417),
        getByName: (doctype, name) async => const {},
      );
      expect(doc, isNull);
    });
  });

  test('SDK_FRAPPE_SDK_USES_L3: production wiring declares no server dedup '
      'hook, so the pre-retry check runs', () {
    expect(FrappeSDK.serverHasDedupHook, isFalse);
  });
}
