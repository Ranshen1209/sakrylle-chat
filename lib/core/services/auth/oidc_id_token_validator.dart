import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:jose/jose.dart';

class OidcValidationException implements Exception {
  const OidcValidationException(this.message);

  final String message;

  @override
  String toString() => message;
}

class OidcConfiguration {
  const OidcConfiguration({
    required this.issuer,
    required this.authorizationEndpoint,
    required this.tokenEndpoint,
    required this.jwksUri,
    this.revocationEndpoint,
    this.endSessionEndpoint,
  });

  final Uri issuer;
  final Uri authorizationEndpoint;
  final Uri tokenEndpoint;
  final Uri jwksUri;
  final Uri? revocationEndpoint;
  final Uri? endSessionEndpoint;

  factory OidcConfiguration.fromJson(Map<String, dynamic> json) {
    Uri requiredUri(String key) {
      final value = json[key]?.toString() ?? '';
      if (value.isEmpty) {
        throw OidcValidationException('OIDC discovery missing $key');
      }
      return Uri.parse(value);
    }

    Uri? optionalUri(String key) {
      final value = json[key]?.toString() ?? '';
      return value.isEmpty ? null : Uri.parse(value);
    }

    return OidcConfiguration(
      issuer: requiredUri('issuer'),
      authorizationEndpoint: requiredUri('authorization_endpoint'),
      tokenEndpoint: requiredUri('token_endpoint'),
      jwksUri: requiredUri('jwks_uri'),
      revocationEndpoint: optionalUri('revocation_endpoint'),
      endSessionEndpoint: optionalUri('end_session_endpoint'),
    );
  }
}

class OidcIdTokenValidator {
  OidcIdTokenValidator({
    required String issuer,
    required this._clientId,
    http.Client? httpClient,
    this._clockSkewSeconds = 60,
  }) : _issuer = Uri.parse(issuer),
       _httpClient = httpClient ?? http.Client();

  final Uri _issuer;
  final String _clientId;
  final http.Client _httpClient;
  final int _clockSkewSeconds;

  OidcConfiguration? _configuration;
  final _age = Stopwatch()..start();
  Duration? _configuredAt;
  Duration? _keysAt;
  Duration? _lastForced;
  Map<String, JsonWebKeyStore>? _keys;
  Future<Map<String, JsonWebKeyStore>>? _loadingKeys;
  Future<OidcConfiguration>? _discovering;

  Future<http.Response> _get(Uri uri) async {
    final request = http.Request('GET', uri)..followRedirects = false;
    final response = await _httpClient.send(request);
    return http.Response.fromStream(response);
  }

  Future<OidcConfiguration> get configuration async {
    final cached = _configuration;
    if (cached != null &&
        _age.elapsed - _configuredAt! < const Duration(hours: 1)) {
      return cached;
    }
    final pending = _discovering;
    if (pending != null) return pending;
    final next = _discover();
    _discovering = next;
    try {
      return await next;
    } finally {
      if (identical(_discovering, next)) _discovering = null;
    }
  }

  Future<OidcConfiguration> _discover() async {
    final response = await _get(
      _issuer.resolve('/.well-known/openid-configuration'),
    ).timeout(const Duration(seconds: 10));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw OidcValidationException(
        'OIDC discovery failed: ${response.statusCode}',
      );
    }

    final json = _decodeObject(response.body, 'OIDC discovery');
    final config = OidcConfiguration.fromJson(json);
    if (config.issuer.toString() != _issuer.toString()) {
      throw OidcValidationException('OIDC discovery issuer mismatch');
    }
    void check(Uri? actual, String path) {
      if (actual != null &&
          actual.toString() != _issuer.resolve(path).toString()) {
        throw const OidcValidationException('Unexpected discovery endpoint');
      }
    }

    check(config.authorizationEndpoint, '/oauth/authorize');
    check(config.tokenEndpoint, '/oauth/token');
    check(config.jwksUri, '/.well-known/jwks.json');
    check(config.revocationEndpoint, '/oauth/revoke');
    check(config.endSessionEndpoint, '/oauth/logout');
    _configuredAt = _age.elapsed;
    _configuration = config;
    return config;
  }

  Future<Map<String, dynamic>> verifyIdToken({
    required String idToken,
    String? expectedNonce,
  }) async {
    if (idToken.isEmpty) {
      throw const OidcValidationException('Missing id_token');
    }

    final parts = idToken.split('.');
    if (parts.length != 3 ||
        parts.any((part) => part.isEmpty) ||
        idToken.length > 32768) {
      throw const OidcValidationException('Invalid JWS');
    }
    final header = _decodeObject(
      utf8.decode(base64Url.decode(base64Url.normalize(parts.first))),
      'JWS header',
    );
    final kid = header['kid'];
    if (header['alg'] != 'RS256' ||
        kid is! String ||
        kid.trim().isEmpty ||
        header.keys.any((k) => !const {'alg', 'kid', 'typ'}.contains(k))) {
      throw const OidcValidationException('Unexpected signing parameters');
    }
    final store = await _keyFor(kid);
    final JsonWebToken jwt;
    try {
      jwt = await JsonWebToken.decodeAndVerify(idToken, store);
    } catch (_) {
      throw const OidcValidationException('Invalid signed id_token');
    }
    final claims = jwt.claims.toJson();

    _validateIssuer(claims['iss']);
    _validateAudience(claims['aud']);
    final sub = claims['sub'];
    if (sub is! String ||
        sub.trim().isEmpty ||
        (claims.containsKey('azp') && claims['azp'] != _clientId)) {
      throw const OidcValidationException(
        'Invalid subject or authorized party',
      );
    }
    _validateTimeClaims(claims);
    if (expectedNonce != null) {
      _validateNonce(claims['nonce'], expectedNonce);
    }

    return claims;
  }

  Future<JsonWebKeyStore> _keyFor(String kid) async {
    final cached = _keys;
    final fresh =
        cached != null && _age.elapsed - _keysAt! < const Duration(minutes: 10);
    if (fresh) {
      final known = cached[kid];
      if (known != null) return known;
    }
    var work = _loadingKeys;
    if (work == null) {
      if (fresh) {
        final last = _lastForced;
        if (last != null && _age.elapsed - last < const Duration(seconds: 30)) {
          throw const OidcValidationException('Unrecognized key id');
        }
        _lastForced = _age.elapsed;
      }
      work = _fetchKeys();
      _loadingKeys = work;
    }
    try {
      final current = await work;
      final match = current[kid];
      if (match == null) {
        throw const OidcValidationException('Unrecognized key id');
      }
      return match;
    } finally {
      if (identical(_loadingKeys, work)) _loadingKeys = null;
    }
  }

  Future<Map<String, JsonWebKeyStore>> _fetchKeys() async {
    final config = await configuration;
    final response = await _get(
      config.jwksUri,
    ).timeout(const Duration(seconds: 10));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw OidcValidationException('OIDC JWKS failed: ${response.statusCode}');
    }

    final jwks = _decodeObject(response.body, 'OIDC JWKS');
    final rawKeys = jwks['keys'];
    if (rawKeys is! List || rawKeys.isEmpty) {
      throw const OidcValidationException('OIDC JWKS contains no keys');
    }

    final stores = <String, JsonWebKeyStore>{};
    final seen = <String>{};
    for (final raw in rawKeys) {
      if (raw is! Map<String, dynamic>) {
        throw const OidcValidationException('Invalid JWK');
      }
      final id = raw['kid'];
      if (id is! String || id.trim().isEmpty || !seen.add(id)) {
        throw const OidcValidationException('Invalid or duplicate key id');
      }
      if (raw['kty'] != 'RSA' || raw['alg'] != 'RS256' || raw['use'] != 'sig') {
        continue;
      }
      if (raw['n'] is! String ||
          raw['e'] is! String ||
          (raw.containsKey('key_ops') &&
              (raw['key_ops'] is! List ||
                  !(raw['key_ops'] as List).contains('verify')))) {
        throw const OidcValidationException('Invalid verification key');
      }
      final publicKey = JsonWebKey.fromJson({
        for (final name in ['kid', 'alg', 'use', 'kty', 'n', 'e'])
          name: raw[name],
      });
      stores[id] = JsonWebKeyStore()..addKey(publicKey);
    }
    if (stores.isEmpty) {
      throw const OidcValidationException('No verification keys');
    }
    _keys = stores;
    _keysAt = _age.elapsed;
    return stores;
  }

  void _validateIssuer(Object? value) {
    if (value != _issuer.toString()) {
      throw const OidcValidationException('Invalid id_token issuer');
    }
  }

  void _validateAudience(Object? value) {
    final single =
        value == _clientId ||
        (value is List && value.length == 1 && value.single == _clientId);
    if (!single) {
      throw const OidcValidationException('Invalid id_token audience');
    }
  }

  void _validateTimeClaims(Map<String, dynamic> claims) {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final exp = _intClaim(claims['exp']);
    if (exp == null || exp <= now - _clockSkewSeconds) {
      throw const OidcValidationException('id_token expired');
    }

    final nbf = _intClaim(claims['nbf']);
    if (claims.containsKey('nbf') &&
        (nbf == null || nbf > now + _clockSkewSeconds || nbf >= exp)) {
      throw const OidcValidationException('id_token not yet valid');
    }

    final iat = _intClaim(claims['iat']);
    if (iat == null || iat >= exp || iat > now + _clockSkewSeconds) {
      throw const OidcValidationException('id_token issued in the future');
    }
  }

  void _validateNonce(Object? value, String expectedNonce) {
    if (value != expectedNonce) {
      throw const OidcValidationException('Invalid id_token nonce');
    }
  }

  int? _intClaim(Object? value) => value is int ? value : null;

  static Map<String, dynamic> _decodeObject(String body, String label) {
    try {
      final json = jsonDecode(body);
      if (json is Map<String, dynamic>) return json;
    } catch (_) {}
    throw OidcValidationException('$label response is not a JSON object');
  }
}
