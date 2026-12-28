import 'dart:async';
import 'dart:io';

/// Handle to a one-shot loopback OAuth redirect server.
class LoopbackCallback {
  LoopbackCallback({
    required this.redirectUri,
    required this.future,
    required this.close,
  });

  /// The redirect_uri the authorization request must use (with bound port).
  final String redirectUri;

  /// Resolves with the full callback [Uri] (query contains code/state/error),
  /// or throws on timeout.
  final Future<Uri> future;

  /// Shut down the underlying server.
  final Future<void> Function() close;
}

/// Bind an ephemeral loopback server and wait for a single `/callback` request.
Future<LoopbackCallback> startLoopbackServer({
  String? expectedState,
  Duration timeout = const Duration(minutes: 5),
}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final completer = Completer<Uri>();
  var claimed = false;
  final authority = '127.0.0.1:${server.port}';
  server.listen(
    (HttpRequest request) async {
      final response = request.response;
      var accepted = false;
      try {
        response.headers.set('Cache-Control', 'no-store');
        response.headers.set('Referrer-Policy', 'no-referrer');
        if (request.method != 'GET' ||
            request.headers.value('host') != authority ||
            request.uri.hasAuthority ||
            request.uri.path != '/callback' ||
            request.uri.hasFragment ||
            claimed) {
          response.statusCode = HttpStatus.notFound;
          return;
        }
        final params = request.uri.queryParametersAll;
        if (params.values.any((v) => v.length != 1) ||
            (expectedState != null &&
                params['state']?.single != expectedState) ||
            params.containsKey('code') == params.containsKey('error')) {
          response.statusCode = HttpStatus.badRequest;
          return;
        }
        claimed = accepted = true;
        response.headers.contentType = ContentType.html;
        response.write(
          '<!doctype html><meta charset="utf-8">'
          '<title>Sakrylle Chat</title>'
          '<p>已收到回调，请返回 Sakrylle Chat 查看结果。</p>'
          '<p>Return to Sakrylle Chat to see the result.</p>',
        );
      } catch (_) {
        // Never echo callback data or socket errors.
      } finally {
        try {
          await response.close().timeout(const Duration(seconds: 2));
        } catch (_) {}
        if (accepted && !completer.isCompleted) completer.complete(request.uri);
      }
    },
    onError: (Object _, StackTrace __) {
      // Ignore transient socket errors (e.g. client disconnects mid-request).
    },
  );

  final result = completer.future.timeout(timeout);
  // Launch can fail before the caller ever awaits the callback.
  result.ignore();
  return LoopbackCallback(
    redirectUri: 'http://127.0.0.1:${server.port}/callback',
    future: result,
    close: () async {
      await server.close(force: true);
    },
  );
}
