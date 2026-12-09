import 'skr_resolver.dart';
import 'sns_resolver.dart';
import 'srs_resolver.dart';

/// The Solana name suffixes the recipient and watch-address fields accept,
/// routed to the registry that owns each: `.sol` through [SrsResolver], `.sns`
/// through [SnsResolver], `.skr` through [SkrResolver].
///
/// Each suffix is read from its own registry only. `alice.sol` and
/// `alice.sns` are separate names that can belong to different wallets.
class SolanaNameResolver {
  const SolanaNameResolver._();

  /// Check if an input looks like a name any Solana resolver handles.
  static bool isDomain(String input) =>
      SrsResolver.isSolDomain(input) ||
      SnsResolver.isSnsDomain(input) ||
      SkrResolver.isSkrDomain(input);

  /// Resolve a Solana name to an address, or null if it does not exist or
  /// cannot be resolved safely. [fresh] skips every resolver's cache.
  static Future<String?> resolve(String domain, {bool fresh = false}) {
    if (SrsResolver.isSolDomain(domain)) {
      return SrsResolver.resolve(domain, fresh: fresh);
    }
    if (SkrResolver.isSkrDomain(domain)) {
      return SkrResolver.resolve(domain, fresh: fresh);
    }
    return SnsResolver.resolve(domain, fresh: fresh);
  }
}
