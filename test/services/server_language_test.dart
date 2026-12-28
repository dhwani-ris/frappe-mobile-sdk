import 'package:flutter_test/flutter_test.dart';
import 'package:frappe_mobile_sdk/src/api/client.dart';
import 'package:frappe_mobile_sdk/src/services/translation_service.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('the server is asked to answer in the language of the app', () async {
    final asked = <String?>[];
    final client = FrappeClient(
      'http://x',
      httpClient: MockClient((request) async {
        asked.add(request.headers['Accept-Language']);
        return http.Response('{}', 200);
      }),
    );
    final translations = TranslationService(client);

    await client.rest.get('/api/method/ping');
    await translations.setLocale('hi');
    await client.rest.get('/api/method/ping');
    await client.rest.post('/api/method/ping', body: {});
    await translations.clearAll();
    await client.rest.get('/api/method/ping');

    expect(asked, [null, 'hi', 'hi', null]);
  });
}
