/// Constants for the swap feature.
class SwapConstants {
  const SwapConstants._();

  /// mallow's integrator fee on every swap — 50 bps = 0.5%. Sent to Jupiter
  /// as `referralFee` together with the referral account from config.
  static const int referralFeeBps = 50;

  /// Lamports the Max button leaves untouched when selling native SOL:
  /// 0.01 SOL. Beyond the network and priority fee, Jupiter needs SOL for
  /// the rent of every account the swap opens: a temporary wrapped-SOL
  /// account and, when the wallet does not hold the bought token yet, that
  /// token's account. Without enough left it refuses to quote at all
  /// ("Failed to get quotes"). Measured on mainnet with a wallet holding none
  /// of the bought token, the smallest reserve it accepted was about 0.005
  /// SOL into USDC and 0.006 SOL into JUP, varying with the route, so 0.004
  /// (staking's reserve) failed Max for every token a wallet did not already
  /// hold. 0.01 leaves room for a costlier route.
  static const int maxReserveLamports = 10000000;

  /// [maxReserveLamports] as the user reads it.
  static const String maxReserveLabel = '0.01 SOL';

  /// How long a quote stays fresh before the sheet re-fetches it.
  static const Duration quoteRefreshInterval = Duration(seconds: 5);
}
