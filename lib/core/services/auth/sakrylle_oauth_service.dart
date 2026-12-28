import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

import '../../models/oauth_tokens.dart';
import 'loopback_redirect_server_stub.dart'
    if (dart.library.io) 'loopback_redirect_server.dart';
import 'oidc_id_token_validator.dart';
import 'secure_storage_service.dart';

/// An authorization server rejection, after the callback state is verified.
class OAuthAuthorizationException implements Exception {
  const OAuthAuthorizationException(this.code);

  final String code;

  @override
  String toString() => 'OAuth authorization rejected';
}

/// Whether OAuth should use a loopback HTTP redirect (desktop) instead of a
/// custom URL scheme. Web never uses loopback; mobile and macOS keep the
/// existing `sakrylle-chat://` custom scheme.
bool shouldUseLoopback(TargetPlatform platform, {bool isWeb = false}) {
  if (isWeb) return false;
  return platform == TargetPlatform.windows || platform == TargetPlatform.linux;
}

/// OAuth 2.0 Authorization Code + PKCE service for Sakrylle API.
///
/// Implements the full OIDC login flow for Sakrylle Chat:
/// - Issuer: https://oidc1.sakrylle.com
/// - Client type: public (no client_secret)
/// - PKCE: S256 mandatory
class SakrylleOAuthService {
  SakrylleOAuthService._();
  static final SakrylleOAuthService instance = SakrylleOAuthService._();

  static const String _issuer = 'https://oidc1.sakrylle.com';
  static const String _clientId = 'sakrylle-chat';
  static const String _scopes =
      'openid profile email models:read chat.completions:create responses:create account:read offline_access';

  static const String _customSchemeRedirectUri =
      'sakrylle-chat://oauth/callback';

  final SecureStorageService _secure = SecureStorageService.instance;
  final OidcIdTokenValidator _idTokenValidator = OidcIdTokenValidator(
    issuer: _issuer,
    clientId: _clientId,
  );

  // Storage keys
  static const String _accessTokenKey = 'access_token';
  static const String _refreshTokenKey = 'refresh_token';
  static const String _expiresAtKey = 'expires_at';
  static const String _refreshExpiresAtKey = 'refresh_expires_at';
  static const String _idTokenKey = 'id_token';

  final _subjects = Expando<String>();
  final expired = ValueNotifier<int>(0);
  int _epoch = 0;
  bool _blocked = false;
  bool _authorizing = false;
  Future<void> _tail = Future<void>.value();
  Future<OAuthTokens>? _refresh;
  int _refreshEpoch = -1;

  Future<T> _serial<T>(Future<T> Function() run) {
    final next = _tail.then((_) => run());
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return next;
  }

  void _check(int epoch) {
    if (_epoch != epoch || _blocked) throw StateError('Session changed');
  }

  Future<void> _expire(int epoch) async {
    if (_epoch != epoch) return;
    _blocked = true;
    _epoch++;
    final clearing = _serial(_secure.clearOAuthTokens);
    expired.value++;
    await clearing;
  }

  Future<http.Response> _post(Uri uri, Map<String, String> fields) async {
    final client = http.Client();
    try {
      final request = http.Request('POST', uri)
        ..followRedirects = false
        ..bodyFields = fields;
      return await client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(const Duration(seconds: 15));
    } finally {
      client.close();
    }
  }

  Future<void> _commit(
    int epoch,
    OAuthTokens tokens, {
    required bool login,
    int? previousRefreshExpiresAt,
  }) {
    return _serial(() async {
      if (epoch != _epoch || (!login && _blocked)) {
        throw StateError('Session changed');
      }
      try {
        if (login) await _secure.clearOAuthTokens();
        await _storeTokens(tokens, previousRefreshExpiresAt);
        if (epoch != _epoch) throw StateError('Session changed');
        _blocked = false;
      } catch (_) {
        if (epoch == _epoch) _blocked = true;
        await _secure.clearOAuthTokens();
        rethrow;
      }
    });
  }

  // --- Public API ---

  /// Whether the user is currently logged in (has a valid access token).
  Future<bool> get isLoggedIn async {
    final token = await accessToken;
    return token.isNotEmpty;
  }

  /// Get the current access token, or empty string if not logged in.
  Future<String> get accessToken async {
    final epoch = _epoch;
    return _serial(() async {
      if (_blocked || epoch != _epoch) return '';
      final token = await _secure.getOAuthToken(_accessTokenKey);
      final exp = await _getExpiresAt();
      return !_blocked &&
              epoch == _epoch &&
              DateTime.now().millisecondsSinceEpoch ~/ 1000 < exp
          ? token
          : '';
    });
  }

  /// Get the current id_token, or null if not available.
  Future<String?> get idToken async {
    final epoch = _epoch;
    return _serial(() async {
      final token = await _secure.getOAuthToken(_idTokenKey);
      return _blocked || epoch != _epoch || token.isEmpty ? null : token;
    });
  }

  /// Get user info from a verified id_token payload (name, email, etc.).
  Future<Map<String, dynamic>?> get userInfo async {
    final epoch = _epoch;
    final token = await idToken;
    if (token == null) return null;
    try {
      final info = await _idTokenValidator.verifyIdToken(idToken: token);
      return epoch == _epoch && !_blocked ? info : null;
    } on OidcValidationException {
      // Expired profile data cannot invalidate a newer session.
      return null;
    }
  }

  /// Start the OAuth authorization flow.
  /// Returns the [OAuthTokens] on success, or throws on failure.
  Future<OAuthTokens> authorize() async {
    if (kIsWeb) throw UnsupportedError('Native sign-in only');
    if (_authorizing) throw StateError('Authorization in progress');
    _authorizing = true;
    _blocked = true;
    final epoch = ++_epoch;
    try {
      final tokens = await _authorizeOnce(epoch);
      await _commit(epoch, tokens, login: true);
      _check(epoch);
      return tokens;
    } finally {
      _authorizing = false;
    }
  }

  Future<OAuthTokens> _authorizeOnce(int epoch) async {
    final pkce = _generatePkce();
    final state = _generateState();
    final nonce = _generateState();
    final config = await _idTokenValidator.configuration;
    if (epoch != _epoch) throw StateError('Session changed');

    if (shouldUseLoopback(defaultTargetPlatform, isWeb: kIsWeb)) {
      return _authorizeLoopback(config, pkce, state, nonce, epoch);
    }
    return _authorizeCustomScheme(config, pkce, state, nonce, epoch);
  }

  Future<OAuthTokens> _authorizeCustomScheme(
    OidcConfiguration config,
    ({String verifier, String challenge}) pkce,
    String state,
    String nonce,
    int epoch,
  ) async {
    final authUrl = _buildAuthUrl(
      authorizationEndpoint: config.authorizationEndpoint,
      redirectUri: _customSchemeRedirectUri,
      codeChallenge: pkce.challenge,
      state: state,
      nonce: nonce,
    );
    debugPrint('[OAuth] Starting Sakrylle authorize flow (custom scheme)');
    final result = await FlutterWebAuth2.authenticate(
      url: authUrl.toString(),
      callbackUrlScheme: 'sakrylle-chat',
    );
    return _completeAuthorization(
      Uri.parse(result),
      epoch: epoch,
      state: state,
      verifier: pkce.verifier,
      nonce: nonce,
      redirectUri: _customSchemeRedirectUri,
    );
  }

  Future<OAuthTokens> _authorizeLoopback(
    OidcConfiguration config,
    ({String verifier, String challenge}) pkce,
    String state,
    String nonce,
    int epoch,
  ) async {
    final cb = await startLoopbackServer(expectedState: state);
    try {
      final authUrl = _buildAuthUrl(
        authorizationEndpoint: config.authorizationEndpoint,
        redirectUri: cb.redirectUri,
        codeChallenge: pkce.challenge,
        state: state,
        nonce: nonce,
      );
      debugPrint('[OAuth] Starting Sakrylle authorize flow (loopback)');
      final launched = await launchUrl(
        authUrl,
        mode: LaunchMode.externalApplication,
      );
      if (!launched) {
        throw Exception('Failed to open system browser for OAuth');
      }
      final callbackUri = await cb.future;
      return _completeAuthorization(
        callbackUri,
        epoch: epoch,
        state: state,
        verifier: pkce.verifier,
        nonce: nonce,
        redirectUri: cb.redirectUri,
      );
    } finally {
      await cb.close();
    }
  }

  /// Completes the flow from the callback [uri] (used ONLY to read the
  /// `code`/`state`/`error` query params). [redirectUri] is the value that was
  /// registered with the authorization server and MUST be the one sent to the
  /// token endpoint — do not derive it from [uri].
  Future<OAuthTokens> _completeAuthorization(
    Uri uri, {
    required int epoch,
    required String state,
    required String verifier,
    required String nonce,
    required String redirectUri,
  }) async {
    if (redirectUri == _customSchemeRedirectUri &&
        (uri.scheme != 'sakrylle-chat' ||
            uri.authority != 'oauth' ||
            uri.path != '/callback')) {
      throw const FormatException('Unexpected redirect');
    }
    final callbackParameters = oauthCallbackParameters(uri);
    if (callbackParameters['state'] != state) {
      throw Exception('OAuth state mismatch: possible CSRF attack');
    }
    final code = callbackParameters['code'];
    if (code == null || code.isEmpty) {
      final error = callbackParameters['error'] ?? 'unknown';
      throw OAuthAuthorizationException(error);
    }
    if (epoch != _epoch) throw StateError('Session changed');
    final tokens = await exchangeCode(
      code,
      verifier,
      redirectUri: redirectUri,
      expectedNonce: nonce,
    );
    return tokens;
  }

  /// Exchange an authorization code for tokens.
  Future<OAuthTokens> exchangeCode(
    String code,
    String verifier, {
    required String redirectUri,
    String? expectedNonce,
  }) async {
    final config = await _idTokenValidator.configuration;
    final response = await _post(config.tokenEndpoint, {
      'grant_type': 'authorization_code',
      'code': code,
      'redirect_uri': redirectUri,
      'client_id': _clientId,
      'code_verifier': verifier,
    });

    final body = _decodeResponseObject(response.body);
    if (response.statusCode != 200) {
      throw Exception(
        _oauthErrorMessage('Token exchange failed', response, body),
      );
    }

    final tokens = OAuthTokens.fromJson(body);
    await _verifyTokenResponse(
      tokens,
      expectedNonce: expectedNonce,
      code: code,
    );
    return tokens;
  }

  /// Refresh the access token using the stored refresh token.
  /// Returns new tokens, or throws if refresh fails.
  Future<OAuthTokens> refreshTokens() {
    if (_blocked) return Future.error(StateError('Session unavailable'));
    final epoch = _epoch;
    final current = _refresh;
    if (current != null && _refreshEpoch == epoch) return current;
    late final Future<OAuthTokens> work;
    work = _rotate(epoch).whenComplete(() {
      if (identical(_refresh, work)) _refresh = null;
    });
    _refreshEpoch = epoch;
    _refresh = work;
    return work;
  }

  Future<OAuthTokens> _rotate(int epoch) async {
    final (refreshToken, refreshExpiresAt, subject, hasSession) = await _serial(
      () async {
        _check(epoch);
        final refresh = await _secure.getOAuthToken(_refreshTokenKey);
        final present =
            refresh.isNotEmpty ||
            (await _secure.getOAuthToken(_accessTokenKey)).isNotEmpty;
        return (
          refresh,
          await _getRefreshExpiresAt(),
          await _secure.getOAuthToken('verified_sub'),
          present,
        );
      },
    );
    _check(epoch);
    if (hasSession && subject.trim().isEmpty) {
      await _expire(epoch);
      throw const OidcValidationException('Missing verified session subject');
    }
    if (refreshToken.isEmpty) {
      throw Exception('No refresh token available');
    }

    if (refreshExpiresAt != null &&
        DateTime.now().millisecondsSinceEpoch ~/ 1000 >= refreshExpiresAt) {
      await _expire(epoch);
      throw Exception('Refresh token expired');
    }

    final config = await _idTokenValidator.configuration;
    _check(epoch);
    final response = await _post(config.tokenEndpoint, {
      'grant_type': 'refresh_token',
      'refresh_token': refreshToken,
      'client_id': _clientId,
    });

    final body = _decodeResponseObject(response.body);
    if (response.statusCode != 200) {
      if (_isInvalidRefreshToken(body)) {
        await _expire(epoch);
      }
      throw Exception(
        _oauthErrorMessage('Token refresh failed', response, body),
      );
    }

    final tokens = OAuthTokens.fromJson(body);
    await _verifyTokenResponse(tokens, requireIdToken: false);
    final refreshedSubject = _subjects[tokens];
    if (refreshedSubject != null && refreshedSubject != subject) {
      await _expire(epoch);
      throw const OidcValidationException('Session subject changed');
    }
    await _commit(
      epoch,
      tokens,
      login: false,
      previousRefreshExpiresAt: refreshExpiresAt,
    );
    _check(epoch);
    return tokens;
  }

  /// Get a valid access token, refreshing if necessary.
  /// Returns the access token, or empty string if not logged in.
  Future<String> getValidAccessToken() async {
    final epoch = _epoch;
    final (token, expiresAt) = await _serial(() async {
      if (_blocked || epoch != _epoch) return ('', 0);
      return (
        await _secure.getOAuthToken(_accessTokenKey),
        await _getExpiresAt(),
      );
    });
    if (_blocked || epoch != _epoch || token.isEmpty) return '';
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    // If token expires in less than 5 minutes, refresh.
    if (now > expiresAt - 300) {
      try {
        final newTokens = await refreshTokens();
        return epoch == _epoch && !_blocked ? newTokens.accessToken : '';
      } catch (_) {
        return '';
      }
    }

    return token;
  }

  /// Logout: clear local storage first, then best-effort revoke remote tokens.
  Future<void> logout() async {
    _blocked = true;
    _epoch++;
    await _serial(() async {
      var refresh = '';
      var access = '';
      var extra = <String>[];
      try {
        refresh = await _secure.getOAuthToken(_refreshTokenKey);
        access = await _secure.getOAuthToken(_accessTokenKey);
        final encoded = await _secure.getOAuthToken('extra_access');
        if (encoded.isNotEmpty) {
          extra = List<String>.from(jsonDecode(encoded) as List);
        }
      } finally {
        try {
          await _secure.clearOAuthTokens();
        } finally {
          unawaited(_revokeStoredTokens(refresh, access, extra));
        }
      }
    });
  }

  /// Optional user action after local sign-out. A launched browser does
  /// not confirm termination of the browser's own authenticated session.
  Future<bool> openBrowserLogout() async {
    if (kIsWeb || !_blocked || _authorizing) return false;
    final epoch = _epoch;
    try {
      final uri = (await _idTokenValidator.configuration).endSessionEndpoint;
      if (uri == null || epoch != _epoch || _authorizing || !_blocked) {
        return false;
      }
      return await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      return false;
    }
  }

  // --- Internal helpers ---

  /// Generate PKCE code_verifier and code_challenge (S256).
  ({String verifier, String challenge}) _generatePkce() {
    final random = Random.secure();
    final bytes = List<int>.generate(32, (_) => random.nextInt(256));
    final verifier = base64Url.encode(bytes).replaceAll('=', '');
    final digest = sha256.convert(utf8.encode(verifier));
    final challenge = base64Url.encode(digest.bytes).replaceAll('=', '');
    return (verifier: verifier, challenge: challenge);
  }

  /// Generate a random state string for CSRF protection.
  String _generateState() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  /// Build the authorization URL.
  Uri _buildAuthUrl({
    required Uri authorizationEndpoint,
    required String redirectUri,
    required String codeChallenge,
    required String state,
    required String nonce,
  }) {
    return authorizationEndpoint.replace(
      queryParameters: {
        'response_type': 'code',
        'client_id': _clientId,
        'redirect_uri': redirectUri,
        'scope': _scopes,
        'state': state,
        'code_challenge': codeChallenge,
        'code_challenge_method': 'S256',
        'nonce': nonce,
      },
    );
  }

  Future<void> _verifyTokenResponse(
    OAuthTokens tokens, {
    String? expectedNonce,
    String? code,
    bool requireIdToken = true,
  }) async {
    if (tokens.accessToken.isEmpty) {
      throw Exception('Token response missing access_token');
    }
    if (tokens.tokenType?.toLowerCase() != 'bearer' ||
        tokens.expiresIn <= 0 ||
        (tokens.refreshTokenExpiresIn != null &&
            tokens.refreshTokenExpiresIn! <= 0) ||
        (tokens.refreshToken != null && tokens.refreshToken!.isEmpty)) {
      throw const OidcValidationException('Invalid token metadata');
    }
    final idToken = tokens.idToken;
    if (idToken == null || idToken.isEmpty) {
      if (requireIdToken) {
        throw Exception('Token response missing id_token');
      }
      return;
    }
    final claims = await _idTokenValidator.verifyIdToken(
      idToken: idToken,
      expectedNonce: expectedNonce,
    );
    void checkBinding(String name, String? value) {
      if (!claims.containsKey(name)) return;
      if (value == null) throw const OidcValidationException('Missing binding');
      final bytes = sha256.convert(ascii.encode(value)).bytes.take(16).toList();
      if (claims[name] != base64Url.encode(bytes).replaceAll('=', '')) {
        throw const OidcValidationException('Invalid token binding');
      }
    }

    checkBinding('at_hash', tokens.accessToken);
    checkBinding('c_hash', code);
    _subjects[tokens] = claims['sub'] as String;
  }

  /// Store tokens in secure storage.
  Future<void> _storeTokens(
    OAuthTokens tokens,
    int? previousRefreshExpiresAt,
  ) async {
    final subject = _subjects[tokens];
    if (subject != null) await _secure.setOAuthToken('verified_sub', subject);
    if (tokens.scope != null) {
      await _secure.setOAuthToken('scope', tokens.scope!);
    }
    if (tokens.groupId != null) {
      await _secure.setOAuthToken('group_id', tokens.groupId.toString());
    }
    if (tokens.additionalAccessTokens.isNotEmpty) {
      await _secure.setOAuthToken(
        'extra_access',
        jsonEncode(tokens.additionalAccessTokens),
      );
    }
    await _secure.setOAuthToken(_accessTokenKey, tokens.accessToken);
    if (tokens.refreshToken != null) {
      await _secure.setOAuthToken(_refreshTokenKey, tokens.refreshToken!);
    }
    await _secure.setOAuthToken(
      _expiresAtKey,
      tokens.accessTokenExpiresAt.toString(),
    );
    final refreshExpiresAt = tokens.cappedRefreshTokenExpiresAt(
      previousRefreshExpiresAt,
    );
    if (refreshExpiresAt != null) {
      await _secure.setOAuthToken(
        _refreshExpiresAtKey,
        refreshExpiresAt.toString(),
      );
    }
    await _secure.setOAuthToken(_idTokenKey, tokens.idToken ?? '');
  }

  /// Get the access token expiration time.
  Future<int> _getExpiresAt() async {
    final value = await _secure.getOAuthToken(_expiresAtKey);
    return int.tryParse(value) ?? 0;
  }

  Future<int?> _getRefreshExpiresAt() async {
    final value = await _secure.getOAuthToken(_refreshExpiresAtKey);
    return int.tryParse(value);
  }

  Future<void> _revokeToken(
    OidcConfiguration config,
    String token,
    String hint,
  ) async {
    if (token.isEmpty) return;
    final endpoint = config.revocationEndpoint;
    if (endpoint == null) return;

    final response = await _post(endpoint, {
      'token': token,
      'client_id': _clientId,
      'token_type_hint': hint,
    });
    if (response.statusCode < 200 || response.statusCode >= 300) {
      debugPrint('[OAuth] Token revocation failed: ${response.statusCode}');
    }
  }

  Future<void> _revokeStoredTokens(
    String refreshToken,
    String accessToken,
    List<String> extra,
  ) async {
    try {
      final config = await _idTokenValidator.configuration;
      for (final (token, hint) in [
        (refreshToken, 'refresh_token'),
        (accessToken, 'access_token'),
        for (final token in (extra.toSet()..remove(accessToken)))
          (token, 'access_token'),
      ]) {
        try {
          await _revokeToken(config, token, hint);
        } catch (_) {
          debugPrint('[OAuth] Remote revocation unavailable');
        }
      }
    } catch (_) {
      debugPrint('[OAuth] Discovery unavailable after local logout');
    }
  }

  Map<String, dynamic> _decodeResponseObject(String body) {
    try {
      final json = jsonDecode(body);
      if (json is Map<String, dynamic>) return json;
    } catch (_) {}
    return const <String, dynamic>{};
  }

  String _oauthErrorMessage(
    String prefix,
    http.Response response,
    Map<String, dynamic> body,
  ) {
    return '$prefix: ${response.statusCode}';
  }

  bool _isInvalidRefreshToken(Map<String, dynamic> body) {
    final error = body['error']?.toString();
    return error == 'invalid_grant' || error == 'invalid_token';
  }
}

@visibleForTesting
Map<String, String> oauthCallbackParameters(Uri uri) {
  if (uri.hasQuery && uri.hasFragment) {
    throw const FormatException('Mixed callback parameters');
  }
  final values = uri.hasFragment
      ? Uri.parse('?${uri.fragment}').queryParametersAll
      : uri.queryParametersAll;
  if (values.values.any((v) => v.length != 1) ||
      (values.containsKey('code') && values.containsKey('error'))) {
    throw const FormatException('Ambiguous callback parameters');
  }
  return values.map((key, value) => MapEntry(key, value.single));
}
