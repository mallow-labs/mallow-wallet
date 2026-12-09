import '../../../core/utils/address_format.dart' show isLikelySolanaAddress;
import '../../../shared/utils/chain.dart' show isEthereumAddress;

/// Whether a raw (non-domain) [input] is a well-formed address on a chain the
/// watch flows support.
///
/// A length-only check is not enough: `Chain.fromAddress` (used by
/// `addViewOnlyWallet`) falls through to Solana for anything it doesn't
/// recognise, so a truncated EVM address (`0x…`, 41 chars) or non-base58
/// garbage inside the 32–44 range would be persisted as a bogus "Solana"
/// watch wallet — it then rides along in every feed read, permanently empty,
/// with nothing telling the user why.
bool isWatchableAddress(String input) {
  // Anything 0x-prefixed is meant to be EVM; require the full 40 hex chars
  // rather than letting a mistyped one fall back to the base58 branch.
  if (input.startsWith('0x')) return isEthereumAddress(input);
  // Tezos (`tz1…`/`KT1…`) addresses are base58 in the same 32–44 range, so
  // this also admits them — `Chain.fromAddress` tags those Tezos.
  return isLikelySolanaAddress(input);
}
