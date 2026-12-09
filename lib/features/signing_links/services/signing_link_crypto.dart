import 'dart:math';
import 'dart:typed_data';

import 'package:pinenacl/x25519.dart' as nacl;

const _alphabet = '123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz';

/// Each character's value, or -1, by code unit.
final Int8List _values = () {
  final values = Int8List(128)..fillRange(0, 128, -1);
  for (var i = 0; i < _alphabet.length; i++) {
    values[_alphabet.codeUnitAt(i)] = i;
  }
  return values;
}();

/// Ten base58 digits at a time: 58^10 is the largest power below 2^63.
const _chunkDigits = 10;
final BigInt _chunk = BigInt.from(58).pow(_chunkDigits);

/// Decodes base58 (the Bitcoin alphabet), or throws a [FormatException].
///
/// A signing link's payload is base58 of whatever length its sender chose.
/// The usual digit-at-a-time decoder takes a second for a few dozen
/// transactions; this one works ten digits at a time on a big integer, which
/// keeps the longest payload the wallet accepts to a few milliseconds.
Uint8List base58Decode(String text) {
  var zeros = 0;
  while (zeros < text.length && text.codeUnitAt(zeros) == 0x31) {
    zeros++;
  }
  var value = BigInt.zero;
  var i = zeros;
  while (i < text.length) {
    final end = min(i + _chunkDigits, text.length);
    var part = 0;
    var scale = 1;
    for (; i < end; i++) {
      final unit = text.codeUnitAt(i);
      final digit = unit < 128 ? _values[unit] : -1;
      if (digit < 0) throw const FormatException('Invalid base58');
      part = part * 58 + digit;
      scale *= 58;
    }
    value = value * BigInt.from(scale) + BigInt.from(part);
  }
  if (value == BigInt.zero) return Uint8List(zeros);
  var hex = value.toRadixString(16);
  if (hex.length.isOdd) hex = '0$hex';
  final bytes = Uint8List(zeros + hex.length ~/ 2);
  for (var j = 0; j < hex.length; j += 2) {
    bytes[zeros + j ~/ 2] =
        _nibble(hex.codeUnitAt(j)) << 4 | _nibble(hex.codeUnitAt(j + 1));
  }
  return bytes;
}

int _nibble(int unit) => unit <= 0x39 ? unit - 0x30 : unit - 0x61 + 10;

/// Encodes [bytes] as base58; the inverse of [base58Decode].
String base58Encode(List<int> bytes) {
  var zeros = 0;
  while (zeros < bytes.length && bytes[zeros] == 0) {
    zeros++;
  }
  const hexDigits = '0123456789abcdef';
  final hex = StringBuffer();
  for (var i = zeros; i < bytes.length; i++) {
    final byte = bytes[i];
    hex
      ..write(hexDigits[byte >> 4 & 0xf])
      ..write(hexDigits[byte & 0xf]);
  }
  // Least significant digit first, reversed at the end.
  final units = <int>[];
  var value = hex.isEmpty ? BigInt.zero : BigInt.parse('$hex', radix: 16);
  while (value > BigInt.zero) {
    var part = (value % _chunk).toInt();
    value = value ~/ _chunk;
    final last = value == BigInt.zero;
    for (var digit = 0; digit < _chunkDigits; digit++) {
      if (last && part == 0) break;
      units.add(_alphabet.codeUnitAt(part % 58));
      part ~/= 58;
    }
  }
  for (var i = 0; i < zeros; i++) {
    units.add(0x31);
  }
  return String.fromCharCodes(units.reversed);
}

/// The encryption signing links use: X25519 key agreement, then
/// XSalsa20-Poly1305, as NaCl's `crypto_box` defines it. The wallet makes
/// one key pair per connection, so no two apps share a key and ending a
/// connection ends what its key can read.
abstract final class SigningLinkBox {
  static const keyLength = 32;
  static const nonceLength = 24;

  /// A new secret key, from the platform's secure random source.
  static Uint8List newSecretKey() =>
      Uint8List.fromList(nacl.PrivateKey.generate().asTypedList);

  static Uint8List publicKeyOf(Uint8List secretKey) =>
      Uint8List.fromList(nacl.PrivateKey(secretKey).publicKey.asTypedList);

  static nacl.Box _box(Uint8List secretKey, Uint8List theirPublicKey) =>
      nacl.Box(
        myPrivateKey: nacl.PrivateKey(secretKey),
        theirPublicKey: nacl.PublicKey(theirPublicKey),
      );

  /// The plain text of [cipher], or null when it was not encrypted with this
  /// pair of keys and [nonce]: a forged, damaged or misdirected payload.
  static Uint8List? open({
    required Uint8List secretKey,
    required Uint8List theirPublicKey,
    required Uint8List nonce,
    required Uint8List cipher,
  }) {
    if (nonce.length != nonceLength || theirPublicKey.length != keyLength) {
      return null;
    }
    try {
      return _box(
        secretKey,
        theirPublicKey,
      ).decrypt(nacl.EncryptedMessage(nonce: nonce, cipherText: cipher));
    } catch (_) {
      // The library throws a bare string when the authenticator fails.
      return null;
    }
  }

  /// Encrypts [plain] under a fresh random nonce.
  static ({Uint8List nonce, Uint8List cipher}) seal({
    required Uint8List secretKey,
    required Uint8List theirPublicKey,
    required Uint8List plain,
    Random? random,
  }) {
    final source = random ?? Random.secure();
    final nonce = Uint8List.fromList([
      for (var i = 0; i < nonceLength; i++) source.nextInt(256),
    ]);
    final sealed = _box(secretKey, theirPublicKey).encrypt(plain, nonce: nonce);
    return (nonce: nonce, cipher: Uint8List.fromList(sealed.cipherText));
  }
}
