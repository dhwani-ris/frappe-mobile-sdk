import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/api/client.dart';
import 'package:frappe_mobile_sdk/src/api/document_service.dart';

/// Apps extend these classes, for example to read a server error in their own
/// way. A new parameter on an overridden method, even an optional one, stops
/// such an app from compiling. This file fails to compile when that happens:
/// put the new option somewhere else.
class _AppDocuments extends DocumentService {
  _AppDocuments(super.restHelper);

  @override
  Future<Map<String, dynamic>> createDocument(
    String doctype,
    Map<String, dynamic> data, {
    bool useFrappeClient = false,
  }) => super.createDocument(doctype, data, useFrappeClient: useFrappeClient);

  @override
  Future<Map<String, dynamic>> updateDocument(
    String doctype,
    String name,
    Map<String, dynamic> data,
  ) => super.updateDocument(doctype, name, data);
}

class _AppClient extends FrappeClient {
  _AppClient(super.baseUrl);

  @override
  Future<dynamic> call(
    String method, {
    Map<String, dynamic>? args,
    String httpMethod = 'POST',
  }) => super.call(method, args: args, httpMethod: httpMethod);
}

void main() {
  test('an app that overrides the client and document methods of beta.5 '
      'still compiles', () {
    final client = _AppClient('http://localhost');
    expect(_AppDocuments(client.rest), isA<DocumentService>());
  });
}
