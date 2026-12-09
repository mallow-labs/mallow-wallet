import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/features/signing_links/models/signing_link.dart';
import 'package:mallow_wallet/features/signing_links/services/signing_link_crypto.dart';

const _key = 'WpSggvhoqoVW4XJvfjsB52dvVunYSQWrz6XiuMQVsCf';
const _nonce = 'KJft8f661xPqD6M5oHmn7U42LTwaLKMug';
final _payload = base58Encode(List.filled(40, 7));

Uri _link(
  String method, {
  Map<String, String> parameters = const {},
  String base = 'mallowwallet://v1/',
}) => Uri.parse(base + method).replace(queryParameters: parameters);

Map<String, String> _connect({String redirect = 'exampleapp://connected'}) => {
  'app_url': 'https://app.example.org',
  'dapp_encryption_public_key': _key,
  'redirect_link': redirect,
};

Map<String, String> _request({String redirect = 'exampleapp://signed'}) => {
  'dapp_encryption_public_key': _key,
  'nonce': _nonce,
  'redirect_link': redirect,
  'payload': _payload,
};

void main() {
  group('SigningLink.matches', () {
    test('takes both forms of the namespace, valid or not', () {
      expect(SigningLink.matches(Uri.parse('mallowwallet://v1/connect')), true);
      expect(
        SigningLink.matches(Uri.parse('mallowwallet://v1/nonsense')),
        true,
      );
      expect(
        SigningLink.matches(Uri.parse('https://mallow.art/ul/v1/signMessage')),
        true,
      );
    });

    test('leaves every other link alone', () {
      for (final link in [
        'mallowwallet://browser/open?url=https%3A%2F%2Fexample.org',
        'mallowwallet://wc?uri=wc%3Aabc',
        'mallowwallet://auth/callback?twitter=confirm',
        'mallowwallet://v2/connect',
        'mallowwallet://v1/connect/extra',
        'mallowwallet://v1',
        'https://mallow.art/artwork/abc',
        'https://mallow.art/ul/v2/connect',
        'https://mallow.art/ul/v1',
        'https://evil.example/ul/v1/connect',
        'https://sub.mallow.art/ul/v1/connect',
        'http://mallow.art/ul/v1/connect',
        'wc:abc@2?symKey=00',
      ]) {
        expect(SigningLink.matches(Uri.parse(link)), false, reason: link);
      }
    });
  });

  group('SigningLink.tryParse', () {
    test('reads a connect link', () {
      final link = SigningLink.tryParse(
        _link('connect', parameters: {..._connect(), 'cluster': 'devnet'}),
      )!;
      expect(link.method, SigningLinkMethod.connect);
      expect(base58Encode(link.dappKey), _key);
      expect(link.redirect, Uri.parse('exampleapp://connected'));
      expect(link.appUrl, 'https://app.example.org');
      expect(link.cluster, 'devnet');
      expect(link.nonce, isNull);
      expect(link.payload, isNull);
    });

    test('reads every request method, in either form of the link', () {
      for (final method in SigningLinkMethod.values) {
        if (method == SigningLinkMethod.connect) continue;
        for (final base in [
          'mallowwallet://v1/',
          'https://mallow.art/ul/v1/',
        ]) {
          final link = SigningLink.tryParse(
            _link(method.name, parameters: _request(), base: base),
          )!;
          expect(link.method, method);
          expect(link.nonce, hasLength(24));
          expect(link.payload, hasLength(40));
          expect(link.appUrl, isNull);
        }
      }
    });

    test('refuses an unknown method', () {
      expect(
        SigningLink.tryParse(_link('signIn', parameters: _request())),
        isNull,
      );
      // Method names are exact: the wire is case-sensitive.
      expect(
        SigningLink.tryParse(_link('SignMessage', parameters: _request())),
        isNull,
      );
    });

    test('refuses a missing parameter', () {
      for (final missing in _connect().keys) {
        expect(
          SigningLink.tryParse(
            _link('connect', parameters: _connect()..remove(missing)),
          ),
          isNull,
          reason: missing,
        );
      }
      for (final missing in _request().keys) {
        expect(
          SigningLink.tryParse(
            _link('signMessage', parameters: _request()..remove(missing)),
          ),
          isNull,
          reason: missing,
        );
      }
    });

    test('refuses a repeated parameter', () {
      // Two readers of one link must never disagree about which value
      // counts: the redirect is where the answer goes.
      final repeated = Uri.parse(
        '${_link('connect', parameters: _connect())}'
        '&redirect_link=otherapp%3A%2F%2Fx',
      );
      expect(SigningLink.tryParse(repeated), isNull);
    });

    test('refuses a key or nonce of the wrong size', () {
      expect(
        SigningLink.tryParse(
          _link(
            'connect',
            parameters: {
              ..._connect(),
              'dapp_encryption_public_key': base58Encode(List.filled(31, 1)),
            },
          ),
        ),
        isNull,
      );
      expect(
        SigningLink.tryParse(
          _link(
            'signMessage',
            parameters: {
              ..._request(),
              'nonce': base58Encode(List.filled(23, 1)),
            },
          ),
        ),
        isNull,
      );
      expect(
        SigningLink.tryParse(
          _link(
            'signMessage',
            parameters: {..._request(), 'nonce': 'not base58 0OIl'},
          ),
        ),
        isNull,
      );
    });

    test('refuses a payload too short to authenticate, or too long', () {
      expect(
        SigningLink.tryParse(
          _link(
            'signMessage',
            parameters: {
              ..._request(),
              'payload': base58Encode(List.filled(15, 1)),
            },
          ),
        ),
        isNull,
      );
      expect(
        SigningLink.tryParse(
          _link(
            'signMessage',
            parameters: {
              ..._request(),
              'payload': '2' * (SigningLink.maxPayloadLength + 1),
            },
          ),
        ),
        isNull,
      );
    });

    test('refuses a fragment', () {
      expect(
        SigningLink.tryParse(
          Uri.parse('${_link('connect', parameters: _connect())}#x'),
        ),
        isNull,
      );
    });

    test('never prints its parameters', () {
      final link = SigningLink.tryParse(
        _link('connect', parameters: _connect()),
      )!;
      expect('$link', 'SigningLink(connect, <redacted>)');
    });
  });

  group('parseSigningLinkRedirect', () {
    test("accepts an app's own scheme and an HTTPS address", () {
      for (final redirect in [
        'exampleapp://connected',
        'exampleapp://signed?step=2',
        'com.example.app:/callback',
        'exampleapp:callback',
        'https://app.example.org/wallet/callback',
        'https://app.example.org:8443/callback?x=1#route',
      ]) {
        expect(parseSigningLinkRedirect(redirect), isNotNull, reason: redirect);
      }
    });

    test('refuses a link that is not an app waiting for an answer', () {
      for (final redirect in [
        '',
        'callback',
        '/callback',
        '//app.example.org/callback',
        'http://app.example.org/callback',
        'https:///callback',
        'https://user:pass@app.example.org/callback',
        'javascript:alert(1)',
        'JavaScript:alert(1)',
        'data:text/html,hello',
        'file:///etc/passwd',
        'content://media/external',
        'intent://scan/#Intent;scheme=zxing;end',
        'tel:+15551234',
        'sms:+15551234',
        'mailto:someone@example.org',
        'market://details?id=com.example',
        'itms-apps://apps.apple.com/app/id1',
        'mallowwallet://browser/open?url=https%3A%2F%2Fexample.org',
        'mallowwallet://v1/connect',
        'wc:abc@2?symKey=00',
        'exampleapp://a b',
        'exampleapp://a\nb',
        'example app://x',
        '1app://x',
        'exampleapp://${'a' * 2100}',
      ]) {
        expect(parseSigningLinkRedirect(redirect), isNull, reason: redirect);
      }
      expect(parseSigningLinkRedirect(null), isNull);
    });
  });

  test('a redirect is tied to its app scheme or its HTTPS origin', () {
    String base(String link) => signingLinkRedirectBase(Uri.parse(link));
    expect(base('exampleapp://connected'), 'exampleapp:');
    expect(base('exampleapp://signed?x=1'), base('exampleapp://connected'));
    expect(base('otherapp://connected'), isNot(base('exampleapp://connected')));
    expect(base('https://app.example.org/a'), 'https://app.example.org');
    expect(
      base('https://app.example.org/b?x=1'),
      base('https://app.example.org/a'),
    );
    expect(
      base('https://evil.example/a'),
      isNot(base('https://app.example.org/a')),
    );
    expect(
      base('https://app.example.org:8443/a'),
      isNot(base('https://app.example.org/a')),
    );
  });

  group('signingLinkAnswer', () {
    test('adds its parameters to the redirect', () {
      expect(
        signingLinkAnswer(Uri.parse('exampleapp://signed'), {
          'nonce': 'abc',
          'data': 'def',
        }).toString(),
        'exampleapp://signed?nonce=abc&data=def',
      );
    });

    test('keeps the parameters and fragment the redirect came with', () {
      expect(
        signingLinkAnswer(
          Uri.parse('https://app.example.org/callback?step=2#route'),
          {'errorCode': '4001'},
        ).toString(),
        'https://app.example.org/callback?step=2&errorCode=4001#route',
      );
    });

    test('encodes a space as %20 and escapes separators', () {
      final answer = signingLinkAnswer(Uri.parse('exampleapp://signed'), {
        'errorMessage': 'User rejected the request. a&b=c',
      });
      expect(
        answer.toString(),
        'exampleapp://signed?errorMessage=User%20rejected%20the%20request.'
        '%20a%26b%3Dc',
      );
      expect(
        answer.queryParameters['errorMessage'],
        'User rejected the request. a&b=c',
      );
    });

    test('returns the redirect unchanged with nothing to add', () {
      final redirect = Uri.parse('exampleapp://disconnected');
      expect(signingLinkAnswer(redirect, const {}), redirect);
    });
  });
}
