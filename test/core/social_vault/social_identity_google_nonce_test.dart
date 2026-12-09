import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:mallow_wallet/core/config/environment.dart';
import 'package:mallow_wallet/core/social_vault/apple_web_sign_in.dart';
import 'package:mallow_wallet/core/social_vault/social_identity.dart';

/// Stands in for the platform's Google sign-in, and behaves like Android's
/// Credential Manager: a request with the same parameters as an earlier one
/// gets the token that one got, while a request with a new nonce gets a new
/// token.
class _CachingGoogleSignIn extends GoogleSignInPlatform {
  final inits = <InitParameters>[];
  final _issued = <String?, String>{};

  String? get _nonce => inits.last.nonce;

  AuthenticationResults _result() => AuthenticationResults(
    user: const GoogleSignInUserData(email: 'user@example.com', id: '1'),
    authenticationTokens: AuthenticationTokenData(
      idToken: _issued.putIfAbsent(_nonce, () => 'token-${_issued.length}'),
    ),
  );

  @override
  Future<void> init(InitParameters params) async => inits.add(params);

  @override
  Future<AuthenticationResults?> attemptLightweightAuthentication(
    AttemptLightweightAuthenticationParameters params,
  ) async => _result();

  @override
  bool supportsAuthenticate() => true;

  @override
  Future<AuthenticationResults> authenticate(
    AuthenticateParameters params,
  ) async => _result();

  @override
  bool authorizationRequiresUserInteraction() => false;

  @override
  Future<ClientAuthorizationTokenData?> clientAuthorizationTokensForScopes(
    ClientAuthorizationTokensForScopesParameters params,
  ) async => null;

  @override
  Future<ServerAuthorizationTokenData?> serverAuthorizationTokensForScopes(
    ServerAuthorizationTokensForScopesParameters params,
  ) async => null;

  @override
  Future<void> signOut(SignOutParams params) async {}

  @override
  Future<void> disconnect(DisconnectParams params) async {}
}

void main() {
  late _CachingGoogleSignIn platform;
  late PlatformSocialIdentityProvider identity;

  setUp(() {
    platform = _CachingGoogleSignIn();
    GoogleSignInPlatform.instance = platform;
    Config.debugOverrides['GOOGLE_SERVER_CLIENT_ID'] = 'server-client-id';
    Config.debugOverrides['GOOGLE_IOS_CLIENT_ID'] = 'ios-client-id';
    identity = PlatformSocialIdentityProvider(AppleWebSignIn());
  });

  tearDown(() {
    Config.debugOverrides.clear();
    PlatformSocialIdentityProvider.debugFreshGoogleNonce = null;
  });

  group('with a fresh nonce per request (Android)', () {
    setUp(() => PlatformSocialIdentityProvider.debugFreshGoogleNonce = true);

    // The backend accepts an ID token once. A retry after a sign-in that
    // failed past the vault's `open` must not be handed the spent token.
    test('a second sign-in gets a different token', () async {
      final first = await identity.idToken('google');
      final second = await identity.idToken('google');

      expect(first, isNotNull);
      expect(second, isNotNull);
      expect(second, isNot(first));
    });

    test('every request re-initialises with a new nonce', () async {
      await identity.idToken('google');
      await identity.idToken('google', silent: true);
      await identity.idToken('google', chooseAccount: true);

      final nonces = platform.inits.map((p) => p.nonce).toList();
      expect(nonces, hasLength(3));
      expect(nonces, everyElement(isNotNull));
      expect(nonces.toSet(), hasLength(3));
      expect(
        platform.inits.map((p) => p.serverClientId),
        everyElement('server-client-id'),
      );
    });
  });

  group('without a fresh nonce (iOS)', () {
    setUp(() => PlatformSocialIdentityProvider.debugFreshGoogleNonce = false);

    test('initialises once, with no nonce', () async {
      await identity.idToken('google');
      await identity.idToken('google');

      expect(platform.inits, hasLength(1));
      expect(platform.inits.single.nonce, isNull);
    });
  });
}
