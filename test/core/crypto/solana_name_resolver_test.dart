import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/core/crypto/skr_resolver.dart';
import 'package:mallow_wallet/core/crypto/sns_resolver.dart';
import 'package:mallow_wallet/core/crypto/solana_name_resolver.dart';
import 'package:mallow_wallet/core/crypto/srs_resolver.dart';

void main() {
  group('SolanaNameResolver.isDomain', () {
    test('accepts .sol, .sns and .skr', () {
      expect(SolanaNameResolver.isDomain('alice.sol'), isTrue);
      expect(SolanaNameResolver.isDomain('alice.sns'), isTrue);
      expect(SolanaNameResolver.isDomain('alice.skr'), isTrue);
    });

    test('rejects .eth, bare names and addresses', () {
      expect(SolanaNameResolver.isDomain('alice.eth'), isFalse);
      expect(SolanaNameResolver.isDomain('alice'), isFalse);
      expect(
        SolanaNameResolver.isDomain(
          'So11111111111111111111111111111111111111112',
        ),
        isFalse,
      );
    });
  });

  group('suffix routing', () {
    // `alice.sol` and `alice.sns` live in separate registries and can belong
    // to different wallets, so exactly one resolver may claim each suffix.
    test('each suffix belongs to exactly one registry', () {
      for (final (name, srs, sns, skr) in [
        ('alice.sol', true, false, false),
        ('alice.sns', false, true, false),
        ('alice.skr', false, false, true),
      ]) {
        expect(SrsResolver.isSolDomain(name), srs, reason: name);
        expect(SnsResolver.isSnsDomain(name), sns, reason: name);
        expect(SkrResolver.isSkrDomain(name), skr, reason: name);
      }
    });
  });
}
