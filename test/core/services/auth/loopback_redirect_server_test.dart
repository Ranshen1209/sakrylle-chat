import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:sakrylle_chat/core/services/auth/loopback_redirect_server.dart';

void main() {
  test('only the matching GET consumes the pending callback', () async {
    final cb = await startLoopbackServer(expectedState: 's');
    addTearDown(cb.close);
    final url = Uri.parse('${cb.redirectUri}?code=one&state=s');
    expect((await http.post(url)).statusCode, 404);
    expect(
      (await http.get(url.replace(query: 'code=x&state=t'))).statusCode,
      400,
    );
    final receipt = await http.get(url);
    expect(receipt.statusCode, 200);
    expect(receipt.headers['cache-control'], 'no-store');
    expect(receipt.body, isNot(contains('登录成功')));
    expect((await cb.future).queryParameters['code'], 'one');
    expect((await http.get(url)).statusCode, 404);
  });

  test('loopback server resolves with the full callback uri', () async {
    final cb = await startLoopbackServer();
    expect(cb.redirectUri, startsWith('http://127.0.0.1:'));
    expect(cb.redirectUri, endsWith('/callback'));

    final res = await http.get(
      Uri.parse('${cb.redirectUri}?code=abc&state=xyz'),
    );
    expect(res.statusCode, 200);

    final uri = await cb.future;
    expect(uri.queryParameters['code'], 'abc');
    expect(uri.queryParameters['state'], 'xyz');
    await cb.close();
  });

  test('loopback server times out', () async {
    final cb = await startLoopbackServer(
      timeout: const Duration(milliseconds: 200),
    );
    await expectLater(cb.future, throwsA(isA<Exception>()));
    await cb.close();
  });
}
