import 'dart:async';

import 'package:bloc_test/bloc_test.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/core/config/remote_config.dart';
import 'package:mallow_wallet/core/config/remote_config_service.dart';
import 'package:mallow_wallet/core/crypto/wallet_manager.dart';
import 'package:mallow_wallet/core/models/account.dart';
import 'package:mallow_wallet/core/services/active_networks.dart';
import 'package:mallow_wallet/core/services/avatar_service.dart';
import 'package:mallow_wallet/core/services/preferences_service.dart';
import 'package:mallow_wallet/core/session/session_manager.dart';
import 'package:mallow_wallet/di.dart';
import 'package:mallow_wallet/features/portfolio/data/ethereum_token_service.dart';
import 'package:mallow_wallet/features/portfolio/data/session_portfolio_aggregator.dart';
import 'package:mallow_wallet/features/portfolio/data/tezos_token_service.dart';
import 'package:mallow_wallet/features/portfolio/data/token_repository.dart';
import 'package:mallow_wallet/features/portfolio/models/token_balance.dart';
import 'package:mallow_wallet/features/portfolio/services/token_balance_bloc.dart';
import 'package:mallow_wallet/features/send/services/send_bloc.dart';
import 'package:mallow_wallet/features/send/widgets/send_sheet.dart';
import 'package:mallow_wallet/shared/theme/mallow_theme.dart';
import 'package:mallow_wallet/shared/utils/chain.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MockSendBloc extends MockBloc<SendEvent, SendState>
    implements SendBloc {}

class _MockRemoteConfigService extends Mock implements RemoteConfigService {}

class _MockSessionManager extends Mock implements SessionManager {}

class _MockEthereumTokenService extends Mock implements EthereumTokenService {}

class _MockTezosTokenService extends Mock implements TezosTokenService {}

class _MockActiveNetworks extends Mock implements ActiveNetworks {}

class _FakeWalletManager extends Fake implements WalletManager {
  _FakeWalletManager(this.activeAddress);

  final String activeAddress;

  @override
  Future<String> getAddress({Chain chain = Chain.solana}) async =>
      activeAddress;

  @override
  Stream<String> get onWalletChanged => const Stream<String>.empty();
}

class _FakeTokenRepository extends Fake implements TokenRepository {
  _FakeTokenRepository(this._byWallet);

  final Map<String, List<TokenBalance>> _byWallet;

  @override
  Stream<String> get balancesInvalidated => const Stream<String>.empty();

  @override
  Future<List<TokenBalance>> getCachedBalances(String walletAddress) async =>
      _byWallet[walletAddress] ?? const [];

  @override
  Future<DateTime?> getCacheTimestamp(String walletAddress) async => null;

  @override
  Future<List<TokenBalance>> getTokenBalances(String walletAddress) async =>
      _byWallet[walletAddress] ?? const [];

  @override
  Future<void> cacheBalances(
    String walletAddress,
    List<TokenBalance> tokens,
  ) async {}

  @override
  double calculateTotalValue(List<TokenBalance> tokens) =>
      tokens.fold<double>(0, (sum, t) => sum + (t.totalUsdValue ?? 0));

  @override
  ({double? dollarChange, double? percentChange}) calculatePortfolioChange(
    List<TokenBalance> tokens,
  ) => (dollarChange: null, percentChange: null);
}

const _ledgerSol1 = 'LedgerSol1111111111111111111111111111111111';
const _ledgerSol2 = 'LedgerSol2222222222222222222222222222222222';
const _ledgerSol3 = 'LedgerSol3333333333333333333333333333333333';

const _usdcMint = 'EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v';
const _bonkMint = 'DezXAZ8z7PnrnRJjz3wXBoRgixCa6xjnB7YaB1pPB263';

const _ledgerWallets = [
  WalletInfo(
    id: 'w-ledger-1',
    address: _ledgerSol1,
    name: 'Ledger 1',
    walletType: WalletType.ledger,
    chain: 'solana',
  ),
  WalletInfo(
    id: 'w-ledger-2',
    address: _ledgerSol2,
    name: 'Ledger 2',
    walletType: WalletType.ledger,
    chain: 'solana',
  ),
  WalletInfo(
    id: 'w-ledger-3',
    address: _ledgerSol3,
    name: 'Ledger 3',
    walletType: WalletType.ledger,
    chain: 'solana',
  ),
];

/// Opening Send from the FAB (`ActionMenu` → Tokens → Send) calls
/// `showSendSheet(context)` without the tokens tab's `TokenBalanceBloc`, so
/// `showSendSheet` spins up its own instance. That instance must set
/// `aggregateAcrossSession = true` — otherwise an Account holding multiple
/// Solana wallets (e.g. a Ledger account with 3 Solana wallets) shows only the
/// single active wallet's balances instead of the session aggregate displayed
/// in the portfolio tab, and hides tokens held only on the other wallets.
void main() {
  late ValueNotifier<RemoteConfig> config;
  late _MockSendBloc sendBloc;

  void register<T extends Object>(T instance) {
    if (sl.isRegistered<T>()) sl.unregister<T>();
    sl.registerFactory<T>(() => instance);
  }

  setUpAll(() {
    registerFallbackValue(Chain.solana);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesService.create();
    register<PreferencesService>(prefs);
    register<AvatarService>(AvatarService.forTest(Dio()));

    config = ValueNotifier(RemoteConfig.permissive);
    final configService = _MockRemoteConfigService();
    when(() => configService.config).thenReturn(config);
    when(configService.refreshIfStale).thenAnswer((_) async {});
    register<RemoteConfigService>(configService);

    final session = _MockSessionManager();
    when(() => session.sessionWallets).thenReturn(_ledgerWallets);
    register<SessionManager>(session);

    final walletManager = _FakeWalletManager(_ledgerSol1);
    register<WalletManager>(walletManager);

    final tokenRepo = _FakeTokenRepository({
      _ledgerSol1: const [
        TokenBalance(
          mint: TokenBalance.solMint,
          symbol: 'SOL',
          name: 'Solana',
          decimals: 9,
          rawBalance: 1000000000,
          uiBalance: 1.0,
          pricePerToken: 100.0,
          totalUsdValue: 100.0,
          isNative: true,
          isVerified: true,
        ),
        TokenBalance(
          mint: _usdcMint,
          symbol: 'USDC',
          name: 'USD Coin',
          decimals: 6,
          rawBalance: 10000000,
          uiBalance: 10.0,
          pricePerToken: 1.0,
          totalUsdValue: 10.0,
          isVerified: true,
        ),
      ],
      _ledgerSol2: const [
        TokenBalance(
          mint: TokenBalance.solMint,
          symbol: 'SOL',
          name: 'Solana',
          decimals: 9,
          rawBalance: 2500000000,
          uiBalance: 2.5,
          pricePerToken: 100.0,
          totalUsdValue: 250.0,
          isNative: true,
          isVerified: true,
        ),
        TokenBalance(
          mint: _usdcMint,
          symbol: 'USDC',
          name: 'USD Coin',
          decimals: 6,
          rawBalance: 25000000,
          uiBalance: 25.0,
          pricePerToken: 1.0,
          totalUsdValue: 25.0,
          isVerified: true,
        ),
      ],
      _ledgerSol3: const [
        TokenBalance(
          mint: TokenBalance.solMint,
          symbol: 'SOL',
          name: 'Solana',
          decimals: 9,
          rawBalance: 4000000000,
          uiBalance: 4.0,
          pricePerToken: 100.0,
          totalUsdValue: 400.0,
          isNative: true,
          isVerified: true,
        ),
        // Held only on wallet 3 (not the active wallet 1).
        TokenBalance(
          mint: _bonkMint,
          symbol: 'BONK',
          name: 'Bonk',
          decimals: 5,
          rawBalance: 50000000,
          uiBalance: 500.0,
          pricePerToken: 0.01,
          totalUsdValue: 5.0,
          isVerified: true,
        ),
      ],
    });
    register<TokenRepository>(tokenRepo);

    final aggregator = SessionPortfolioAggregator(session, tokenRepo);
    register<SessionPortfolioAggregator>(aggregator);

    final ethTokens = _MockEthereumTokenService();
    when(
      () => ethTokens.getCachedBalances(any()),
    ).thenAnswer((_) async => const []);
    when(
      () => ethTokens.getTokenBalances(any()),
    ).thenAnswer((_) async => const []);
    register<EthereumTokenService>(ethTokens);

    final tezTokens = _MockTezosTokenService();
    when(
      () => tezTokens.getCachedBalances(any()),
    ).thenAnswer((_) async => const []);
    when(
      () => tezTokens.getTokenBalances(any()),
    ).thenAnswer((_) async => const []);
    register<TezosTokenService>(tezTokens);

    final networks = _MockActiveNetworks();
    when(() => networks.isEnabled(any())).thenAnswer((_) async => true);
    when(() => networks.changes).thenAnswer((_) => const Stream<void>.empty());
    register<ActiveNetworks>(networks);

    if (sl.isRegistered<TokenBalanceBloc>()) {
      sl.unregister<TokenBalanceBloc>();
    }
    sl.registerFactory<TokenBalanceBloc>(
      () => TokenBalanceBloc(
        tokenRepo,
        walletManager,
        aggregator,
        ethTokens,
        tezTokens,
        networks,
      ),
    );

    sendBloc = _MockSendBloc();
    whenListen(
      sendBloc,
      const Stream<SendState>.empty(),
      initialState: const SendState.input(),
    );
    register<SendBloc>(sendBloc);
  });

  tearDown(() {
    for (final drop in [
      () => sl.unregister<PreferencesService>(),
      () => sl.unregister<AvatarService>(),
      () => sl.unregister<RemoteConfigService>(),
      () => sl.unregister<SessionManager>(),
      () => sl.unregister<WalletManager>(),
      () => sl.unregister<TokenRepository>(),
      () => sl.unregister<SessionPortfolioAggregator>(),
      () => sl.unregister<EthereumTokenService>(),
      () => sl.unregister<TezosTokenService>(),
      () => sl.unregister<ActiveNetworks>(),
      () => sl.unregister<TokenBalanceBloc>(),
      () => sl.unregister<SendBloc>(),
    ]) {
      drop();
    }
    config.dispose();
  });

  testWidgets(
    'showSendSheet without a caller bloc aggregates balances across all '
    'wallets in a multi-wallet Ledger account',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 3000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: MallowTheme.lightTheme,
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () => showSendSheet(context),
                child: const Text('open send'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('open send'));
      await tester.pumpAndSettle();

      // SOL summed across all 3 Ledger wallets: 1.0 + 2.5 + 4.0 = 7.5 SOL ($750)
      expect(find.text('7.5 SOL'), findsOneWidget);
      expect(find.text('\$750.00'), findsOneWidget);

      // USDC summed across wallets 1 and 2: 10 + 25 = 35 USDC ($35)
      expect(find.text('35 USDC'), findsOneWidget);
      expect(find.text('\$35.00'), findsOneWidget);

      // BONK held only on non-active wallet 3 still appears in the send picker.
      expect(find.text('500 BONK'), findsOneWidget);
      expect(find.text('\$5.00'), findsOneWidget);
    },
  );
}
