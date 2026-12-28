// The overrides only repeat the signatures of beta.5, which is the point.
// ignore_for_file: unnecessary_overrides

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/frappe_mobile_sdk.dart';

/// Apps extend these classes, for example to read a server error in their own
/// way. A new parameter on an overridden method, even an optional one, stops
/// such an app from compiling, and so does a new parameter on a function type
/// that apps implement. This file fails to compile when that happens: put the
/// new option somewhere else.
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

/// A child row form as an app writes it since beta.5.
Widget _appRowForm(
  DocTypeMeta childMeta,
  Map<String, dynamic>? initialData,
  void Function(Map<String, dynamic>) onSubmit, {
  void Function(void Function() submit)? registerSubmit,
  bool readOnly = false,
}) => Text('${childMeta.name} $readOnly', textDirection: TextDirection.ltr);

void main() {
  test('an app that overrides the client and document methods of beta.5 '
      'still compiles', () {
    final client = _AppClient('http://localhost');
    expect(_AppDocuments(client.rest), isA<DocumentService>());
  });

  test('a child row form written for beta.5 still fits, and an app can call '
      'the one it is given', () {
    const ChildTableFormBuilder builder = _appRowForm;
    final form = builder(
      DocTypeMeta.fromJson({'name': 'Row', 'fields': <dynamic>[]}),
      null,
      (_) {},
      registerSubmit: (_) {},
      readOnly: true,
    );
    expect((form as Text).data, 'Row true');
  });
}
