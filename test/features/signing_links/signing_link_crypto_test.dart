import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/features/signing_links/services/signing_link_crypto.dart';
import 'package:solana/base58.dart' as reference;

Uint8List _sequence(int start, int length) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) (start + i) & 0xff]);

/// A fixed "random" source: the bytes of a sequence, in order.
class _Sequence implements Random {
  _Sequence(this._next);
  int _next;
  @override
  int nextInt(int max) => _next++ & 0xff;
  @override
  bool nextBool() => throw UnimplementedError();
  @override
  double nextDouble() => throw UnimplementedError();
}

void main() {
  group('base58', () {
    test('agrees with the reference codec on random bytes', () {
      final random = Random(7);
      for (final length in [0, 1, 2, 9, 10, 11, 31, 32, 33, 64, 257, 1232]) {
        for (var round = 0; round < 8; round++) {
          final bytes = Uint8List.fromList([
            for (var i = 0; i < length; i++) random.nextInt(256),
          ]);
          final text = base58Encode(bytes);
          expect(text, reference.base58encode(bytes));
          expect(base58Decode(text), bytes);
        }
      }
    });

    test('keeps leading zero bytes, and zero digits inside a chunk', () {
      expect(base58Encode([0, 0, 1, 2, 3]), '11Ldp');
      expect(base58Decode('11Ldp'), [0, 0, 1, 2, 3]);
      expect(base58Encode([0, 0, 0]), '111');
      expect(base58Decode('111'), [0, 0, 0]);
      expect(base58Encode(const []), '');
      expect(base58Decode(''), isEmpty);
      // 58^10 and 58^20: every digit of the low chunks is zero.
      for (final power in [10, 20]) {
        final value = BigInt.from(58).pow(power);
        var hex = value.toRadixString(16);
        if (hex.length.isOdd) hex = '0$hex';
        final bytes = [
          for (var i = 0; i < hex.length; i += 2)
            int.parse(hex.substring(i, i + 2), radix: 16),
        ];
        expect(base58Encode(bytes), '2${'1' * power}');
        expect(base58Decode('2${'1' * power}'), bytes);
      }
    });

    test('refuses characters outside the alphabet', () {
      for (final text in ['0', 'O', 'I', 'l', 'abc def', 'é', 'abc\n']) {
        expect(() => base58Decode(text), throwsFormatException);
      }
    });

    test('decodes the longest payload a link may carry quickly', () {
      final random = Random(3);
      final bytes = Uint8List.fromList([
        for (var i = 0; i < 46000; i++) random.nextInt(256),
      ]);
      final watch = Stopwatch()..start();
      final text = base58Encode(bytes);
      final decoded = base58Decode(text);
      watch.stop();
      expect(decoded, bytes);
      // Measured on an idle machine: this codec ~200 ms, the digit-at-a-time
      // one ~7 s. The bound sits below the slow codec's best case and leaves
      // room for a loaded CI node, where 1.5 s was exceeded at 1.56 s.
      expect(watch.elapsedMilliseconds, lessThan(5000));
    });
  });

  group('SigningLinkBox', () {
    // Produced with tweetnacl's `nacl.box` and bs58, the libraries an app
    // on the other side uses: secret keys 1..32 (app) and 101..132 (wallet),
    // nonce 200..223.
    final appSecret = _sequence(1, 32);
    final walletSecret = _sequence(101, 32);
    const appPublic = 'WpSggvhoqoVW4XJvfjsB52dvVunYSQWrz6XiuMQVsCf';
    const walletPublic = '6rvZvM15TRkYozYPXwXPiAMFpXPmiVoTPtCT6uqSLd1X';
    const nonce = 'KJft8f661xPqD6M5oHmn7U42LTwaLKMug';
    const plain = '{"session":"token","message":"2yGEbwRFycPA4WJD4"}';
    const cipher =
        '4raKewfVsLQ8NMP9h3HBgwMPQ9AkaM1myYF9dX9qiURt3in9m7byJopKPMRr7zihFQjN7'
        'Y5VxQtQJQPGkUfd1wz6d';

    test('derives the public keys an app would', () {
      expect(base58Encode(SigningLinkBox.publicKeyOf(appSecret)), appPublic);
      expect(
        base58Encode(SigningLinkBox.publicKeyOf(walletSecret)),
        walletPublic,
      );
    });

    test('opens what an app encrypted', () {
      final opened = SigningLinkBox.open(
        secretKey: walletSecret,
        theirPublicKey: base58Decode(appPublic),
        nonce: base58Decode(nonce),
        cipher: base58Decode(cipher),
      );
      expect(utf8.decode(opened!), plain);
    });

    test('seals what an app can open', () {
      final sealed = SigningLinkBox.seal(
        secretKey: walletSecret,
        theirPublicKey: base58Decode(appPublic),
        plain: Uint8List.fromList(utf8.encode(plain)),
        random: _Sequence(200),
      );
      expect(base58Encode(sealed.nonce), nonce);
      expect(base58Encode(sealed.cipher), cipher);
    });

    test('uses a fresh nonce each time', () {
      final first = SigningLinkBox.seal(
        secretKey: walletSecret,
        theirPublicKey: base58Decode(appPublic),
        plain: Uint8List(8),
      );
      final second = SigningLinkBox.seal(
        secretKey: walletSecret,
        theirPublicKey: base58Decode(appPublic),
        plain: Uint8List(8),
      );
      expect(first.nonce, hasLength(24));
      expect(first.nonce, isNot(second.nonce));
    });

    test('refuses a payload that was changed, or meant for another key', () {
      final bytes = base58Decode(cipher);
      final changed = Uint8List.fromList(bytes)..[20] ^= 1;
      Uint8List? open({
        Uint8List? secretKey,
        Uint8List? cipher,
        Uint8List? nonce,
      }) => SigningLinkBox.open(
        secretKey: secretKey ?? walletSecret,
        theirPublicKey: base58Decode(appPublic),
        nonce: nonce ?? base58Decode('KJft8f661xPqD6M5oHmn7U42LTwaLKMug'),
        cipher: cipher ?? bytes,
      );
      expect(open(), isNotNull);
      expect(open(cipher: changed), isNull);
      expect(open(secretKey: SigningLinkBox.newSecretKey()), isNull);
      expect(open(nonce: _sequence(0, 24)), isNull);
      expect(open(nonce: _sequence(0, 23)), isNull);
      expect(open(cipher: Uint8List(4)), isNull);
    });

    test('makes a different key each time', () {
      final first = SigningLinkBox.newSecretKey();
      expect(first, hasLength(32));
      expect(first, isNot(SigningLinkBox.newSecretKey()));
    });
  });
}
