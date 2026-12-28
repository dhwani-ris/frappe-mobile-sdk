import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/frappe_mobile_sdk.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// An app that catches the error of `initialize()` has handled it. It must not
/// come back as an unhandled error, which the app's crash reporting records.
/// `flutter test` fails a test that leaves one behind.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final dir = await Directory.systemTemp.createTemp('init_failure');
    addTearDown(() => dir.delete(recursive: true));
    // A file where the folder should be: the database cannot be opened.
    final file = await File('${dir.path}/file').create();
    await databaseFactoryFfi.setDatabasesPath('${file.path}/databases');
  });
  setUp(AppDatabaseTestSeam.resetSingleton);

  FrappeSDK sdk() => FrappeSDK(baseUrl: 'http://localhost');
  final fails = throwsA(isA<Exception>());

  test('one caller gets the error once', () async {
    await expectLater(sdk().initialize(), fails);
    await pumpEventQueue();
  });

  test('a caller that joined gets it too', () async {
    final s = sdk();
    final first = expectLater(s.initialize(), fails);
    final joined = expectLater(s.initialize(), fails);
    await Future.wait([first, joined]);
    await pumpEventQueue();
  });
}
