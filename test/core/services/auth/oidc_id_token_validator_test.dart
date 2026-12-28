import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:jose/jose.dart';

import 'package:sakrylle_chat/core/services/auth/oidc_id_token_validator.dart';

void main() {
  const issuer = 'https://oidc1.sakrylle.com';
  const clientId = 'sakrylle-chat';

  late JsonWebKey key;

  JsonWebKey ephemeral(String id) => JsonWebKey.fromJson({
    ...JsonWebKey.generate('RS256', keyBitLength: 2048).toJson(),
    'kid': id,
    'use': 'sig',
    'alg': 'RS256',
  });

  setUp(() {
    key = ephemeral('test-key');
  });

  OidcIdTokenValidator validatorFor(
    JsonWebKey jwk, {
    JsonWebKey Function()? currentKey,
  }) {
    return OidcIdTokenValidator(
      issuer: issuer,
      clientId: clientId,
      httpClient: MockClient((request) async {
        if (request.url.path == '/.well-known/openid-configuration') {
          return http.Response(
            jsonEncode({
              'issuer': issuer,
              'authorization_endpoint': '$issuer/oauth/authorize',
              'token_endpoint': '$issuer/oauth/token',
              'jwks_uri': '$issuer/.well-known/jwks.json',
              'revocation_endpoint': '$issuer/oauth/revoke',
            }),
            200,
          );
        }
        if (request.url.path == '/.well-known/jwks.json') {
          final published = currentKey?.call() ?? jwk;
          return http.Response(
            jsonEncode({
              'keys': [
                {
                  for (final name in ['kid', 'use', 'alg', 'kty', 'n', 'e'])
                    name: published.toJson()[name],
                },
              ],
            }),
            200,
          );
        }
        return http.Response('not found', 404);
      }),
    );
  }

  String signClaims(Map<String, Object?> claims, JsonWebKey jwk) {
    final builder = JsonWebSignatureBuilder()
      ..jsonContent = claims
      ..addRecipient(jwk, algorithm: 'RS256')
      ..setProtectedHeader('kid', jwk.toJson()['kid'])
      ..setProtectedHeader('typ', 'JWT');
    return builder.build().toCompactSerialization();
  }

  Map<String, Object?> validClaims({String nonce = 'nonce-1'}) {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    return {
      'iss': issuer,
      'sub': 'user-1',
      'aud': clientId,
      'exp': now + 3600,
      'iat': now,
      'nonce': nonce,
    };
  }

  test('a new kid coalesces concurrent JWKS reloads', () async {
    var reads = 0;
    var active = key;
    final validator = validatorFor(
      key,
      currentKey: () {
        reads++;
        return active;
      },
    );
    await validator.verifyIdToken(idToken: signClaims(validClaims(), active));
    active = ephemeral('rotated');
    final next = signClaims(validClaims(), active);
    await Future.wait(
      List.generate(8, (_) => validator.verifyIdToken(idToken: next)),
    );
    expect(reads, 2);
    await expectLater(
      validator.verifyIdToken(idToken: signClaims(validClaims(), key)),
      throwsA(isA<OidcValidationException>()),
    );
    expect(reads, 2);
  });

  test(
    'accepts a signed id_token with matching issuer audience and nonce',
    () async {
      final token = signClaims(validClaims(), key);

      final claims = await validatorFor(
        key,
      ).verifyIdToken(idToken: token, expectedNonce: 'nonce-1');

      expect(claims['sub'], 'user-1');
    },
  );

  test('rejects a token with the wrong nonce', () async {
    final token = signClaims(validClaims(nonce: 'nonce-1'), key);

    expect(
      () => validatorFor(
        key,
      ).verifyIdToken(idToken: token, expectedNonce: 'nonce-2'),
      throwsA(isA<OidcValidationException>()),
    );
  });

  test('rejects a token signed by an unknown key', () async {
    final otherKey = ephemeral('other-key');
    final token = signClaims(validClaims(), otherKey);

    expect(
      () => validatorFor(
        key,
      ).verifyIdToken(idToken: token, expectedNonce: 'nonce-1'),
      throwsA(anything),
    );
  });

  test('rejects expired id_tokens', () async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final token = signClaims({...validClaims(), 'exp': now - 120}, key);

    expect(
      () => validatorFor(
        key,
      ).verifyIdToken(idToken: token, expectedNonce: 'nonce-1'),
      throwsA(isA<OidcValidationException>()),
    );
  });
}
