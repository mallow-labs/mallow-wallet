import 'dart:async';

import 'package:bloc_test/bloc_test.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_api/mallow_api.dart';
import 'package:mallow_wallet/core/utils/price_formatter.dart';
import 'package:mallow_wallet/core/config/remote_config.dart';
import 'package:mallow_wallet/core/crypto/wallet_manager.dart';
import 'package:mallow_wallet/core/data/mallow_tokens.dart';
import 'package:mallow_wallet/core/network/auth_service.dart';
import 'package:mallow_wallet/core/network/das_api_service.dart';
import 'package:mallow_wallet/core/network/solana_rpc_service.dart';
import 'package:mallow_wallet/core/security/transaction_auth_gate.dart';
import 'package:mallow_wallet/core/services/ledger_service.dart';
import 'package:mallow_wallet/core/services/marketplace_action_flow.dart';
import 'package:mallow_wallet/core/services/stale_tx_tracker.dart';
import 'package:mallow_wallet/core/services/token_price_service.dart';
import 'package:mallow_wallet/core/services/fee_config.dart';
import 'package:mallow_wallet/core/services/transaction_executor.dart';
import 'package:mallow_wallet/core/services/transaction_pipeline.dart';
import 'package:mallow_wallet/core/realtime/models/account_update.dart';
import 'package:mallow_wallet/di.dart';
import 'package:mallow_wallet/features/artwork/data/market_account_repository.dart';
import 'package:mallow_wallet/features/artwork/services/artwork_edited_signal.dart';
import 'package:mallow_wallet/features/artwork/models/on_chain_asset.dart';
import 'package:mallow_wallet/core/result/app_failure.dart';
import 'package:mallow_wallet/features/curations/services/curation_attribution_store.dart';
import 'package:mallow_wallet/features/market/services/market_bloc.dart';
import 'package:mallow_wallet/features/sale/services/marketplace_config_service.dart';
import 'package:mallow_wallet/features/sale/services/proceeds_calculator.dart'
    show kMallowFeeAddress;
import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';
import 'package:solana/encoder.dart';
import 'package:solana/solana.dart';

import 'market_bloc_test.mocks.dart';
import '../refund_transaction_fixture.dart';

/// The chain authoritatively has no such account (`Listing` / `AuctionConfig`)
/// — the default for the accept-offer eligibility gate.
const MarketAccountRead absentRead = (
  status: OnChainReadStatus.absent,
  account: null,
  pda: 'PdA11111111111111111111111111111111111111111',
  viewSlot: 1,
);

/// The account exists, decoded from [raw].
MarketAccountRead presentRead(Map<String, dynamic> raw) => (
  status: OnChainReadStatus.present,
  account: AccountUpdate.fromJson(raw),
  pda: 'PdA11111111111111111111111111111111111111111',
  viewSlot: 1,
);

/// Always-allow auth gate so existing market tests stay focused on the
/// market pipeline. Threshold behavior is covered separately in
/// transaction_auth_gate_test.dart.
class _AllowAllAuthGate implements TransactionAuthGate {
  @override
  bool requiresAuth(double? usdValue) => false;
  @override
  Future<TransactionAuthOutcome> authorize({
    required double? usdValue,
    required FlowKey flow,
  }) async => TransactionAuthOutcome.allowed;
}

/// Records what the gate is asked to value, then refuses: nothing past the gate
/// matters to the tests that use it.
class _RecordingAuthGate implements TransactionAuthGate {
  final values = <double?>[];

  @override
  bool requiresAuth(double? usdValue) => true;
  @override
  Future<TransactionAuthOutcome> authorize({
    required double? usdValue,
    required FlowKey flow,
  }) async {
    values.add(usdValue);
    return TransactionAuthOutcome.cancelled;
  }
}

TransactionPipeline _makePipeline(
  WalletManager walletManager,
  SolanaRpcService rpcService,
  TransactionAuthGate authGate,
  MallowApiClient api,
  LedgerService ledgerService,
) => TransactionPipeline(
  walletManager,
  rpcService,
  authGate,
  api,
  ledgerService,
);

@GenerateMocks([
  MallowApiClient,
  MallowApiV2Client,
  WalletManager,
  SolanaRpcService,
  AuthService,
  LedgerService,
  DasApiService,
  TokenPriceService,
  MarketplaceConfigService,
  MarketAccountRepository,
  CurationAttributionStore,
])
void main() {
  late MockMallowApiClient mockApi;
  late MockMallowApiV2Client mockApiV2;
  late MockWalletManager mockWalletManager;
  late MockSolanaRpcService mockRpcService;
  late MockAuthService mockAuthService;
  late MockLedgerService mockLedgerService;
  late MockDasApiService mockDasApi;
  late MockTokenPriceService mockPriceService;
  late MockMarketplaceConfigService mockMarketplaceConfig;
  late MockMarketAccountRepository mockMarketAccounts;
  late MockCurationAttributionStore mockCurationAttribution;
  late TransactionAuthGate authGate;
  // Captured emissions of the app-wide artwork fan-out signal.
  var editedMints = <String>[];
  StreamSubscription<String>? editedSub;

  const testWalletAddress = 'HN7cABqLq46Es1jh92dQQisAq662SmxELLLsHHe4YWrH';
  const testMintAccount = '9WzDXwBbmkg8ZTbNMqUxvQRAyrZzDsGYdLVL9zYtAWWM';
  const testSignature =
      '5wHu1qwD7TjGq5mXg1hXNxoZMmcMvisPLfkxGqzxJxbVnC4ZDvDpKsWvBsYxSxSvGmEzMfZZVFKLiCjMrpLnBqTJ';

  // Real wire-format SignedTx with a single self-transfer (1 required
  // signer) so SignedTx.fromBytes inside signSendConfirm can parse it.
  // The mocked signCompiledTx then short-circuits the rest of the flow
  // — we don't need the bytes to be on-chain-valid.
  final testTransactionBase64 = _buildParseableTxBase64(testWalletAddress);

  // A second, byte-distinct parseable tx standing in for the edition buy's
  // `initProofs` setup tx, so batch ORDER is assertable and not just length.
  final setupTransactionBase64 = _buildParseableTxBase64(
    testWalletAddress,
    lamports: 2,
  );

  // Provide dummy values for mockito to use for ApiResponse types
  setUpAll(() {
    provideDummy<BuyEditionTxsResponse>(
      BuyEditionTxsResponse(
        result: [
          BuyEditionTxItem(
            mintAccount: testMintAccount,
            tx: testTransactionBase64,
          ),
        ],
      ),
    );
    // The v1 fallback (`MallowApiClient.getBuyEditionTxs`) still returns the
    // v1 `BuyEditionTx` shape.
    provideDummy<ApiResponse<List<BuyEditionTx>>>(
      ApiResponse<List<BuyEditionTx>>(
        result: [
          BuyEditionTx(mintAccount: testMintAccount, tx: testTransactionBase64),
        ],
      ),
    );
    // Covers every v2 tx-builder that returns the `{ result: { tx } }`
    // envelope (burn, transfer, bid, offers, fixed-price, auctions).
    provideDummy<ApiResponse<UnsignedTxResponse>>(
      ApiResponse<UnsignedTxResponse>(
        result: UnsignedTxResponse(tx: testTransactionBase64),
      ),
    );
    // The builders whose cNFT arm can answer with a prerequisite
    // lookup-table `setupTx` alongside the tx: offers/accept,
    // fixed-price/cancel, auctions/cancel and auctions/settle.
    provideDummy<ApiResponse<UnsignedTxWithSetupResponse>>(
      ApiResponse<UnsignedTxWithSetupResponse>(
        result: UnsignedTxWithSetupResponse(tx: testTransactionBase64),
      ),
    );
    // fixed-price/buy carries the same optional `setupTx` but its own
    // envelope, in which `tx` is OPTIONAL — the builder answers with a
    // `swapTx` instead when the buyer pays in another token.
    provideDummy<ApiResponse<BuyFixedPriceTxResponse>>(
      ApiResponse<BuyFixedPriceTxResponse>(
        result: BuyFixedPriceTxResponse(tx: testTransactionBase64),
      ),
    );
    provideDummy<ApiResponse<ArtworkResult>>(
      const ApiResponse<ArtworkResult>(
        result: ArtworkResult(
          item: NftDetail(mintAccount: testMintAccount, name: 'Dummy'),
        ),
      ),
    );
  });

  setUp(() {
    mockApi = MockMallowApiClient();
    mockApiV2 = MockMallowApiV2Client();
    mockWalletManager = MockWalletManager();
    mockRpcService = MockSolanaRpcService();
    mockAuthService = MockAuthService();
    mockLedgerService = MockLedgerService();
    mockDasApi = MockDasApiService();
    mockPriceService = MockTokenPriceService();
    mockMarketplaceConfig = MockMarketplaceConfigService();
    mockMarketAccounts = MockMarketAccountRepository();
    mockCurationAttribution = MockCurationAttributionStore();
    authGate = _AllowAllAuthGate();
    // No curation view recorded on this device by default — the buy requests
    // then carry no `curationShareSlug`. Attribution tests override.
    when(mockCurationAttribution.shareSlugFor(any)).thenReturn(null);
    // Default on-chain listing state for the accept-offer eligibility gate:
    // no mallow listing, no auction. Individual tests override.
    when(
      mockMarketAccounts.readListing(any),
    ).thenAnswer((_) async => absentRead);
    when(
      mockMarketAccounts.readAuctionConfig(any),
    ).thenAnswer((_) async => absentRead);
    when(mockPriceService.usdValueOfRaw(any, any)).thenReturn(0.0);
    when(mockMarketplaceConfig.get()).thenAnswer(
      (_) async =>
          (primaryBps: 500, secondaryBps: 250, printFeeLamports: 11000000),
    );

    // Default stub for getAddress - used by all tests
    when(
      mockWalletManager.getAddress(),
    ).thenAnswer((_) async => testWalletAddress);
    // Default to "external signer" so the bloc's signing state stays
    // stage-less (matches existing test expectations of
    // `MarketState.signing()`).
    when(mockWalletManager.isLocalSigner()).thenAnswer((_) async => false);
    when(mockAuthService.currentAddress).thenReturn(testWalletAddress);
    when(
      mockLedgerService.signingState,
    ).thenAnswer((_) => const Stream<LedgerSigningState>.empty());
    // `signSendConfirm` swaps in a fresh blockhash for non-co-signed txs
    // before signing. The test fixture builds an unsigned (no
    // pre-attached signatures) tx so this branch always runs — return a
    // base58 placeholder long enough to deserialize as a 32-byte
    // blockhash. (Any 32-byte base58 string works; the mocked signer
    // doesn't actually validate it.)
    when(
      mockRpcService.getLatestBlockhash(),
    ).thenAnswer((_) async => '11111111111111111111111111111111');
  });

  // Real [MarketplaceActionFlow] over the same mocked low-level services the
  // bloc used directly before the flow was extracted — keeps these tests
  // exercising the actual prepare/execute/poll path (not a mocked seam) so
  // behavior parity holds.
  MarketplaceActionFlow makeFlow() => MarketplaceActionFlow(
    mockAuthService,
    TransactionExecutor(
      _makePipeline(
        mockWalletManager,
        mockRpcService,
        authGate,
        mockApi,
        mockLedgerService,
      ),
    ),
    _makePipeline(
      mockWalletManager,
      mockRpcService,
      authGate,
      mockApi,
      mockLedgerService,
    ),
  );

  group('MarketBloc', () {
    group('Buy event', () {
      group('1/1 artwork (usesBuySingleTx)', () {
        blocTest<MarketBloc, MarketState>(
          'uses the v2 fixed-price route for a SOL 1/1 buy',
          setUp: () {
            when(mockApiV2.buyFixedPriceTx(any)).thenAnswer(
              (_) async => ApiResponse<BuyFixedPriceTxResponse>(
                result: BuyFixedPriceTxResponse(tx: testTransactionBase64),
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.oneOfOne,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
                .having(
                  (s) => s.data.mintAccount,
                  'mintAccount',
                  testMintAccount,
                )
                .having((s) => s.data.actionType, 'actionType', 'buy')
                .having((s) => s.data.transactionsBase64, 'transactions', [
                  testTransactionBase64,
                ]),
          ],
          verify: (_) {
            verify(mockApiV2.buyFixedPriceTx(any)).called(1);
          },
        );

        for (final quote in [null, '0', '781760', '4454400']) {
          blocTest<MarketBloc, MarketState>(
            'native buy keeps the listing price when legacy creator rent quote is $quote',
            setUp: () => when(mockApiV2.buyFixedPriceTx(any)).thenAnswer(
              (_) async => ApiResponse<BuyFixedPriceTxResponse>(
                result: BuyFixedPriceTxResponse.fromJson({
                  'tx': testTransactionBase64,
                  if (quote != null) 'creatorRentTopUpLamports': quote,
                }),
              ),
            ),
            build: () => MarketBloc(
              mockApi,
              mockApiV2,
              mockWalletManager,
              mockRpcService,
              mockAuthService,
              mockDasApi,
              makeFlow(),
              mockPriceService,
              const FeeConfig(),
              mockMarketplaceConfig,
              mockMarketAccounts,
              mockCurationAttribution,
            ),
            act: (bloc) => bloc.add(
              const MarketEvent.buy(
                mintAccount: testMintAccount,
                supplyType: SupplyType.oneOfOne,
                pricePerUnit: MarketPrice(rawAmount: 10000000),
              ),
            ),
            expect: () => [
              isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
              isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
                  .having(
                    (s) => s.data.totalCost.rawAmount,
                    'buyer price',
                    10000000,
                  )
                  .having(
                    (s) => s.data.mallowFeeLamports,
                    'extra print fee',
                    isNull,
                  ),
            ],
            verify: (_) {
              final request =
                  verify(mockApiV2.buyFixedPriceTx(captureAny)).captured.single
                      as BuyFixedPriceTxRequest;
              expect(request.maxPrice, 10000000);
            },
          );
        }

        // A compressed NFT's buy is compiled against an address lookup table
        // the chain may not have yet; `setupTx` creates it. The executor
        // signs/sends/CONFIRMS each tx before starting the next, so the setup
        // leading the batch is the confirmation barrier. Broadcast in the other
        // order, the buy names a table that does not exist and fails on-chain
        // with an error that reads like a bug — and the buyer has paid the
        // table's rent for nothing.
        blocTest<MarketBloc, MarketState>(
          'a 1/1 buy WITH setupTx puts it FIRST in the batch so the lookup '
          'table exists before the buy is broadcast',
          setUp: () {
            when(mockApiV2.buyFixedPriceTx(any)).thenAnswer(
              (_) async => ApiResponse<BuyFixedPriceTxResponse>(
                result: BuyFixedPriceTxResponse(
                  tx: testTransactionBase64,
                  setupTx: setupTransactionBase64,
                ),
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.oneOfOne,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
                .having(
                  (s) => s.data.transactionsBase64,
                  'transactionsBase64',
                  [setupTransactionBase64, testTransactionBase64],
                )
                // Drives [_onSimulate]'s skip: the leading tx's lamport delta
                // is the table's rent, not the price of the artwork, so
                // simulating it would quote the buyer the wrong number.
                .having((s) => s.data.hasSetupTx, 'hasSetupTx', isTrue),
          ],
        );

        // `tx` is optional on this response because the builder answers with a
        // `swapTx` instead when the buyer pays in a token other than the
        // listing's currency. That route starts with a swap quote the wallet
        // never sends, so it should be unreachable — but a `!` here would turn
        // a server answer we simply cannot act on into a null-check crash that
        // says nothing about what came back.
        blocTest<MarketBloc, MarketState>(
          'a buy response carrying only swapTx fails with copy that names the '
          'swap instead of crashing on a null assertion',
          setUp: () {
            when(mockApiV2.buyFixedPriceTx(any)).thenAnswer(
              (_) async => ApiResponse<BuyFixedPriceTxResponse>(
                result: BuyFixedPriceTxResponse(swapTx: testTransactionBase64),
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.oneOfOne,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>().having(
              (s) => s.failure.message,
              'failure message',
              contains('token swap'),
            ),
          ],
        );

        blocTest<MarketBloc, MarketState>(
          'threads listing currency + price into totalCost (USDC) and '
          'routes the token 1/1 buy through the v2 fixed-price route',
          setUp: () {
            when(mockApiV2.buyFixedPriceTx(any)).thenAnswer(
              (_) async => ApiResponse<BuyFixedPriceTxResponse>(
                result: BuyFixedPriceTxResponse(tx: testTransactionBase64),
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.oneOfOne,
              // 25 USDC at 6 decimals = 25_000_000 atomic.
              pricePerUnit: MarketPrice(
                rawAmount: 25_000_000,
                currencyMint: usdcMint,
              ),
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
                .having(
                  (s) => s.data.totalCost.rawAmount,
                  'totalCost.rawAmount',
                  25_000_000,
                )
                .having(
                  (s) => s.data.totalCost.currencyMint,
                  'totalCost.currencyMint',
                  usdcMint,
                ),
          ],
          verify: (_) {
            verify(mockApiV2.buyFixedPriceTx(any)).called(1);
          },
        );

        blocTest<MarketBloc, MarketState>(
          'multiplies pricePerUnit by quantity for editions',
          setUp: () {
            when(mockApiV2.buyEditionTx(any)).thenAnswer(
              (_) async => BuyEditionTxsResponse(
                result: [
                  BuyEditionTxItem(
                    mintAccount: testMintAccount,
                    tx: testTransactionBase64,
                  ),
                ],
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.limitedEdition,
              quantity: 3,
              // 0.5 SOL per print, ×3 = 1.5 SOL.
              pricePerUnit: MarketPrice(
                rawAmount: 0.5e9,
                currencyMint: solMint,
              ),
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>().having(
              (s) => s.data.totalCost.rawAmount,
              'totalCost.rawAmount',
              1.5e9,
            ),
          ],
        );

        blocTest<MarketBloc, MarketState>(
          'emits error when the v2 fixed-price route fails',
          setUp: () {
            when(
              mockApiV2.buyFixedPriceTx(any),
            ).thenThrow(Exception('API error'));
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.oneOfOne,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>().having(
              (e) => e.failure.message,
              'message',
              contains('Failed to prepare transaction'),
            ),
          ],
        );
      });

      group('Edition artwork (usesBuyEditionTxs)', () {
        blocTest<MarketBloc, MarketState>(
          'transitions to loading then readyToSign for limited edition',
          setUp: () {
            when(mockApiV2.buyEditionTx(any)).thenAnswer(
              (_) async => BuyEditionTxsResponse(
                result: [
                  BuyEditionTxItem(
                    mintAccount: testMintAccount,
                    tx: testTransactionBase64,
                  ),
                ],
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.limitedEdition,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
                .having(
                  (s) => s.data.mintAccount,
                  'mintAccount',
                  testMintAccount,
                )
                .having((s) => s.data.actionType, 'actionType', 'buy'),
          ],
          verify: (_) {
            verify(mockApiV2.buyEditionTx(any)).called(1);
            verifyNever(mockApi.getBuyEditionTxs(any));
          },
        );

        // On-chain allowlist. `setupTx` is the `initProofs` tx that
        // creates the buyer's `proofs` PDA; every `result` tx READS that
        // account, so ordering is not cosmetic — a print broadcast first
        // fails on-chain and burns the buyer's fee. It is a *sibling* of
        // `result` on the wire and is OMITTED (never null) when no setup is
        // needed, which is what every currently-deployed backend does.
        blocTest<MarketBloc, MarketState>(
          'a response WITHOUT setupTx prepares exactly the result txs — no '
          'extra tx to sign, no behaviour change from the deployed backend',
          setUp: () {
            when(mockApiV2.buyEditionTx(any)).thenAnswer(
              (_) async => BuyEditionTxsResponse(
                result: [
                  BuyEditionTxItem(
                    mintAccount: testMintAccount,
                    tx: testTransactionBase64,
                  ),
                ],
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.limitedEdition,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
                .having(
                  (s) => s.data.transactionsBase64,
                  'transactionsBase64',
                  [testTransactionBase64],
                )
                .having((s) => s.data.hasSetupTx, 'hasSetupTx', isFalse),
          ],
        );

        blocTest<MarketBloc, MarketState>(
          'a response WITH setupTx puts it FIRST in the batch so the executor '
          'confirms it before any print is broadcast',
          setUp: () {
            when(mockApiV2.buyEditionTx(any)).thenAnswer(
              (_) async => BuyEditionTxsResponse(
                result: [
                  BuyEditionTxItem(
                    mintAccount: testMintAccount,
                    tx: testTransactionBase64,
                  ),
                ],
                setupTx: setupTransactionBase64,
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.limitedEdition,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
                .having(
                  (s) => s.data.transactionsBase64,
                  'transactionsBase64',
                  [setupTransactionBase64, testTransactionBase64],
                )
                .having((s) => s.data.hasSetupTx, 'hasSetupTx', isTrue),
          ],
        );

        blocTest<MarketBloc, MarketState>(
          'a failed setup tx aborts the buy — the print is never signed or '
          'broadcast against a proofs account that does not exist',
          setUp: () {
            when(
              mockWalletManager.signCompiledTx(
                unsignedTx: anyNamed('unsignedTx'),
                additionalSigners: anyNamed('additionalSigners'),
              ),
            ).thenAnswer(
              (invocation) async =>
                  invocation.namedArguments[#unsignedTx] as SignedTx,
            );
            // The setup tx is the first thing broadcast; failing it must stop
            // the batch rather than fall through to the prints.
            when(
              mockRpcService.sendTransaction(any),
            ).thenThrow(Exception('setup tx failed'));
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          seed: () => TxFlowReady<MarketPrepData, MarketSuccessData>(
            MarketPrepData(
              transactionsBase64: [
                setupTransactionBase64,
                testTransactionBase64,
              ],
              mintAccount: testMintAccount,
              actionType: 'buy',
              flow: AppFlow.editionBuy,
              totalCost: const MarketPrice(rawAmount: 1e9),
              estimatedFeeLamports: 5000,
              hasSetupTx: true,
            ),
          ),
          act: (bloc) => bloc.add(const MarketEvent.confirmAndSign()),
          expect: () => [
            const TxFlowSigning<MarketPrepData, MarketSuccessData>(),
            const TxFlowBroadcasting<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>(),
          ],
          verify: (_) {
            // Exactly one send + one signature: the executor stopped at the
            // setup tx and the print never left the device.
            verify(mockRpcService.sendTransaction(any)).called(1);
            verify(
              mockWalletManager.signCompiledTx(
                unsignedTx: anyNamed('unsignedTx'),
                additionalSigners: anyNamed('additionalSigners'),
              ),
            ).called(1);
          },
        );

        blocTest<MarketBloc, MarketState>(
          'skips the pre-sign simulation when the batch leads with a setup tx',
          setUp: () {
            when(mockApiV2.buyEditionTx(any)).thenAnswer(
              (_) async => BuyEditionTxsResponse(
                result: [
                  BuyEditionTxItem(
                    mintAccount: testMintAccount,
                    tx: testTransactionBase64,
                  ),
                ],
                setupTx: setupTransactionBase64,
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) async {
            bloc.add(
              const MarketEvent.buy(
                mintAccount: testMintAccount,
                supplyType: SupplyType.limitedEdition,
              ),
            );
            await Future<void>.delayed(Duration.zero);
            bloc.add(const MarketEvent.simulate());
          },
          verify: (_) {
            // Simulating the setup tx would report rent for the proofs PDA as
            // the purchase cost; simulating the print behind it fails on the
            // account the setup has not created yet. Neither number belongs on
            // the confirmation sheet, so nothing is simulated at all.
            verifyNever(
              mockRpcService.simulateWithDelta(
                address: anyNamed('address'),
                simulate: anyNamed('simulate'),
              ),
            );
          },
        );

        blocTest<MarketBloc, MarketState>(
          'uses getBuyEditionTxs for open edition',
          setUp: () {
            when(mockApiV2.buyEditionTx(any)).thenAnswer(
              (_) async => BuyEditionTxsResponse(
                result: [
                  BuyEditionTxItem(
                    mintAccount: testMintAccount,
                    tx: testTransactionBase64,
                  ),
                ],
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.openEdition,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>(),
          ],
          verify: (_) {
            verify(mockApiV2.buyEditionTx(any)).called(1);
            verifyNever(mockApi.getBuyEditionTxs(any));
          },
        );

        // A `edition-print` is a *secondary* resale of one already-minted
        // print — the single most common secondary-market purchase. Buying it
        // transfers that token; it does NOT mint a new print. Routing it to the
        // master-edition print builder (which is what the raw `supplyType`
        // heuristic did) builds a transaction for an artwork the seller isn't
        // selling. It must take the fixed-price builder, exactly like a 1/1,
        // and be tagged with the matching kill-switch cell so the entry gate
        // and the signing backstop name the builder that actually ran.
        blocTest<MarketBloc, MarketState>(
          'routes a secondary edition print to the fixed-price builder, not '
          'the master-edition print builder',
          setUp: () {
            when(mockApiV2.buyFixedPriceTx(any)).thenAnswer(
              (_) async => ApiResponse<BuyFixedPriceTxResponse>(
                result: BuyFixedPriceTxResponse(tx: testTransactionBase64),
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.editionPrint,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>().having(
              (s) => s.data.flow,
              'flow',
              AppFlow.fixedPriceBuy,
            ),
          ],
          verify: (_) {
            verify(mockApiV2.buyFixedPriceTx(any)).called(1);
            verifyNever(mockApiV2.buyEditionTx(any));
            verifyNever(mockApi.getBuyEditionTxs(any));
          },
        );

        // The authoritative signal beats the indexer heuristic in BOTH
        // directions. A master edition whose supply is already exhausted can
        // be indexed as `edition-print`; the live DAS edition state (or the
        // server's `isMasterEdition`) says otherwise and the print builder is
        // the correct one. This is the pair that proves the sheet and the
        // builder read one decision — the sheet routes on the same value.
        blocTest<MarketBloc, MarketState>(
          'an authoritative isPrintableMasterEdition overrides the supplyType '
          'heuristic and takes the edition-print builder',
          setUp: () {
            when(mockApiV2.buyEditionTx(any)).thenAnswer(
              (_) async => BuyEditionTxsResponse(
                result: [
                  BuyEditionTxItem(
                    mintAccount: testMintAccount,
                    tx: testTransactionBase64,
                  ),
                ],
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.editionPrint,
              isPrintableMasterEdition: true,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>().having(
              (s) => s.data.flow,
              'flow',
              AppFlow.editionBuy,
            ),
          ],
          verify: (_) {
            verify(mockApiV2.buyEditionTx(any)).called(1);
            verifyNever(mockApiV2.buyFixedPriceTx(any));
          },
        );

        // The converse: an artwork the indexer calls an open/limited edition
        // whose live edition state says it is no longer printable must NOT be
        // sent to the print builder.
        blocTest<MarketBloc, MarketState>(
          'an authoritative isPrintableMasterEdition:false overrides an '
          'open-edition supplyType and takes the fixed-price builder',
          setUp: () {
            when(mockApiV2.buyFixedPriceTx(any)).thenAnswer(
              (_) async => ApiResponse<BuyFixedPriceTxResponse>(
                result: BuyFixedPriceTxResponse(tx: testTransactionBase64),
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.openEdition,
              isPrintableMasterEdition: false,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>().having(
              (s) => s.data.flow,
              'flow',
              AppFlow.fixedPriceBuy,
            ),
          ],
          verify: (_) {
            verify(mockApiV2.buyFixedPriceTx(any)).called(1);
            verifyNever(mockApiV2.buyEditionTx(any));
          },
        );

        blocTest<MarketBloc, MarketState>(
          'falls back to v1 getBuyEditionTxs on the v2 deferral '
          '(off-chain-Merkle-gated editions)',
          setUp: () {
            // The deferral is the status AND the message — a bare 400 is an
            // ordinary rejection and has to propagate, not be replayed on v1.
            when(mockApiV2.buyEditionTx(any)).thenThrow(
              DioException(
                requestOptions: RequestOptions(
                  path: '/tx/fixed-price/buy-edition',
                ),
                response: Response(
                  requestOptions: RequestOptions(
                    path: '/tx/fixed-price/buy-edition',
                  ),
                  statusCode: 400,
                  data: const {
                    'error': {'message': 'User is not whitelisted'},
                  },
                ),
              ),
            );
            when(mockApi.getBuyEditionTxs(any)).thenAnswer(
              (_) async => ApiResponse<List<BuyEditionTx>>(
                result: [
                  BuyEditionTx(
                    mintAccount: testMintAccount,
                    tx: testTransactionBase64,
                  ),
                ],
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.limitedEdition,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>(),
          ],
          verify: (_) {
            verify(mockApiV2.buyEditionTx(any)).called(1);
            verify(mockApi.getBuyEditionTxs(any)).called(1);
          },
        );

        // ── Which copy did I buy? ──────────────────────────────────────────
        //
        // `BuyEditionTxItem` pairs each print's transaction with the address
        // that print will occupy and states the entries are NOT
        // interchangeable: the transaction is already partially signed for
        // that one ephemeral mint key, so it can only ever land there. The
        // wallet used to throw the addresses away (`map((e) => e.tx)`) and
        // report the buy against the MASTER edition, which is the one address
        // the buyer definitely does not now own a new copy of.
        //
        // Two byte-distinct print txs and two distinct mints, so an
        // implementation that zips them in the wrong order fails these tests
        // rather than passing by symmetry.
        final firstPrintTx = _buildParseableTxBase64(
          testWalletAddress,
          lamports: 3,
        );
        final secondPrintTx = _buildParseableTxBase64(
          testWalletAddress,
          lamports: 4,
        );
        const firstPrintMint = 'Pr1nt111111111111111111111111111111111111111';
        const secondPrintMint = 'Pr1nt222222222222222222222222222222222222222';
        const setupSignature = 'S1gSetup11111111111111111111111111111111111';
        const firstPrintSignature = 'S1gPr1nt111111111111111111111111111111111';
        const secondPrintSignature =
            'S1gPr1nt222222222222222222222222222222222';

        blocTest<MarketBloc, MarketState>(
          'keeps every print tx paired with the mint address it is partially '
          'signed for',
          setUp: () {
            when(mockApiV2.buyEditionTx(any)).thenAnswer(
              (_) async => BuyEditionTxsResponse(
                result: [
                  BuyEditionTxItem(
                    mintAccount: firstPrintMint,
                    tx: firstPrintTx,
                  ),
                  BuyEditionTxItem(
                    mintAccount: secondPrintMint,
                    tx: secondPrintTx,
                  ),
                ],
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.limitedEdition,
              quantity: 2,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
                .having(
                  (s) => s.data.transactionsBase64,
                  'transactionsBase64',
                  [firstPrintTx, secondPrintTx],
                )
                // Same order as the txs above — entry i belongs to print i,
                // and only to print i.
                .having((s) => s.data.printMintAccounts, 'printMintAccounts', [
                  firstPrintMint,
                  secondPrintMint,
                ]),
          ],
        );

        blocTest<MarketBloc, MarketState>(
          'reports the prints it bought, not the master edition, and names the '
          'last print for the signature it returns',
          setUp: () {
            when(mockApiV2.buyEditionTx(any)).thenAnswer(
              (_) async => BuyEditionTxsResponse(
                result: [
                  BuyEditionTxItem(
                    mintAccount: firstPrintMint,
                    tx: firstPrintTx,
                  ),
                  BuyEditionTxItem(
                    mintAccount: secondPrintMint,
                    tx: secondPrintTx,
                  ),
                ],
                // The setup tx leads the batch and mints nothing, so it must
                // not shift the tx ↔ mint pairing by one.
                setupTx: setupTransactionBase64,
              ),
            );
            when(
              mockWalletManager.signCompiledTx(
                unsignedTx: anyNamed('unsignedTx'),
                additionalSigners: anyNamed('additionalSigners'),
              ),
            ).thenAnswer(
              (invocation) async =>
                  invocation.namedArguments[#unsignedTx] as SignedTx,
            );
            // One signature per BROADCAST TX, keyed off the bytes rather than
            // the call order: the assertion below is that the mint reported
            // belongs to the transaction whose signature came back, and a
            // call-counter stub would let a reordered batch pass.
            when(mockRpcService.sendTransaction(any)).thenAnswer((
              invocation,
            ) async {
              final sent = (invocation.positionalArguments.first as SignedTx)
                  .encode();
              if (sent == setupTransactionBase64) return setupSignature;
              if (sent == firstPrintTx) return firstPrintSignature;
              if (sent == secondPrintTx) return secondPrintSignature;
              fail('broadcast a tx that was not in the prepared batch');
            });
            when(
              mockRpcService.awaitConfirmationOrThrow(
                any,
                rebroadcast: anyNamed('rebroadcast'),
              ),
            ).thenAnswer((_) async {});
            // The post-broadcast indexer poll is fire-and-forget and outlives
            // this test; ack it on the first attempt so it stops instead of
            // logging swallowed MissingStubErrors into whichever test is
            // running a second later.
            when(
              mockApi.checkTx(any),
            ).thenAnswer((_) async => <String, dynamic>{});
            when(
              mockApi.checkEntry(any),
            ).thenAnswer((_) async => <String, dynamic>{});
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) async {
            bloc.add(
              const MarketEvent.buy(
                mintAccount: testMintAccount,
                supplyType: SupplyType.limitedEdition,
                quantity: 2,
              ),
            );
            await bloc.stream.firstWhere(
              (s) => s is TxFlowReady<MarketPrepData, MarketSuccessData>,
            );
            bloc.add(const MarketEvent.confirmAndSign());
            await bloc.stream.firstWhere(
              (s) => s is TxFlowSuccess<MarketPrepData, MarketSuccessData>,
            );
          },
          verify: (bloc) {
            final state =
                bloc.state as TxFlowSuccess<MarketPrepData, MarketSuccessData>;
            // The executor confirms the batch in order and returns the LAST
            // signature, which is the second print's.
            expect(state.signature, secondPrintSignature);
            // So the copy this success names has to be that same print's mint
            // — not the first print's, and not the master edition's. Both
            // copies are reported, in broadcast order.
            expect(state.result.printMintAccounts, [
              firstPrintMint,
              secondPrintMint,
            ]);
            expect(state.result.printMintAccounts.last, secondPrintMint);
            expect(
              state.result.printMintAccounts,
              isNot(contains(testMintAccount)),
            );
            // `mintAccount` deliberately stays the master edition: it is the
            // artwork the buyer acted on and the mint every post-action
            // consumer keys its refresh and gating off (`notifyArtworkEdited`,
            // the artwork screen's pending-indexer set, curation attribution).
            expect(state.result.mintAccount, testMintAccount);
          },
        );

        // The v1 fallback carries the same `{ mintAccount, tx }` entries and
        // the same partial signature per print, so an off-chain-Merkle-gated
        // edition must not be the one buy that cannot say what it bought.
        blocTest<MarketBloc, MarketState>(
          'keeps the print pairing on the v1 getBuyEditionTxs fallback too',
          setUp: () {
            when(mockApiV2.buyEditionTx(any)).thenThrow(
              DioException(
                requestOptions: RequestOptions(
                  path: '/tx/fixed-price/buy-edition',
                ),
                response: Response(
                  requestOptions: RequestOptions(
                    path: '/tx/fixed-price/buy-edition',
                  ),
                  statusCode: 400,
                  data: const {
                    'error': {'message': 'User is not whitelisted'},
                  },
                ),
              ),
            );
            when(mockApi.getBuyEditionTxs(any)).thenAnswer(
              (_) async => ApiResponse<List<BuyEditionTx>>(
                result: [
                  BuyEditionTx(mintAccount: firstPrintMint, tx: firstPrintTx),
                  BuyEditionTx(mintAccount: secondPrintMint, tx: secondPrintTx),
                ],
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.limitedEdition,
              quantity: 2,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
                .having(
                  (s) => s.data.transactionsBase64,
                  'transactionsBase64',
                  [firstPrintTx, secondPrintTx],
                )
                .having((s) => s.data.printMintAccounts, 'printMintAccounts', [
                  firstPrintMint,
                  secondPrintMint,
                ]),
          ],
        );
      });

      // SYOP ("set your own price") listings carry an on-chain price of 0, and
      // BOTH v2 builders default `maxPrice` to `listing.price`
      // (`req.max_price.unwrap_or(listing.price)`). So the
      // buyer's entered amount MUST travel on the wire — omitting it hands the
      // artist nothing. These tests pin the money path: the entered amount
      // reaches `maxPrice`, a fixed-price buy still sends none (so the backend
      // keeps using the listing price), and a *missing* SYOP amount fails the
      // prepare.
      //
      // An explicitly entered `0` is NOT refused — webapp parity. Its only
      // check is `buyerUIPrice == null` (`BuyEditionModal.onBuyClick`), so a
      // buyer who names 0 on a listing whose seller set no floor buys at 0.
      // The bug was mobile sending *nothing* and silently settling at 0; it was
      // never that 0 is an illegal price.
      group('SYOP listings (buyerSetsPrice)', () {
        // 2.5 SOL — the amount the buyer typed into SetPriceSheet.
        const enteredPrice = MarketPrice(
          rawAmount: 2.5e9,
          currencyMint: solMint,
        );

        blocTest<MarketBloc, MarketState>(
          'sends the entered price as maxPrice on a SYOP 1/1 buy',
          setUp: () {
            when(mockApiV2.buyFixedPriceTx(any)).thenAnswer(
              (_) async => ApiResponse<BuyFixedPriceTxResponse>(
                result: BuyFixedPriceTxResponse(tx: testTransactionBase64),
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.oneOfOne,
              pricePerUnit: enteredPrice,
              buyerSetsPrice: true,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>(),
          ],
          verify: (_) {
            final req =
                verify(mockApiV2.buyFixedPriceTx(captureAny)).captured.single
                    as BuyFixedPriceTxRequest;
            expect(req.maxPrice, 2500000000);
          },
        );

        blocTest<MarketBloc, MarketState>(
          'sends the entered per-print price as maxPrice on a SYOP edition buy',
          setUp: () {
            when(mockApiV2.buyEditionTx(any)).thenAnswer(
              (_) async => BuyEditionTxsResponse(
                result: [
                  BuyEditionTxItem(
                    mintAccount: testMintAccount,
                    tx: testTransactionBase64,
                  ),
                ],
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.limitedEdition,
              pricePerUnit: enteredPrice,
              buyerSetsPrice: true,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>(),
          ],
          verify: (_) {
            final req =
                verify(mockApiV2.buyEditionTx(captureAny)).captured.single
                    as BuyEditionTxsRequest;
            expect(req.maxPrice, 2500000000);
          },
        );

        // Curation referral attribution. The buy request is the ONLY carrier:
        // the backend turns `curationShareSlug` into a `curation:<SLUG>` memo
        // on the buyer-signed transaction and joins the indexed sale back to
        // the curator from it. Drop the field and the curator is silently
        // never credited — nothing downstream can reconstruct it.
        blocTest<MarketBloc, MarketState>(
          'stamps the recorded curation share slug on the v2 fixed-price buy',
          setUp: () {
            when(
              mockCurationAttribution.shareSlugFor(testMintAccount),
            ).thenReturn('ABCDEFGH');
            when(mockApiV2.buyFixedPriceTx(any)).thenAnswer(
              (_) async => ApiResponse<BuyFixedPriceTxResponse>(
                result: BuyFixedPriceTxResponse(tx: testTransactionBase64),
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.oneOfOne,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>(),
          ],
          verify: (_) {
            final req =
                verify(mockApiV2.buyFixedPriceTx(captureAny)).captured.single
                    as BuyFixedPriceTxRequest;
            expect(req.curationShareSlug, 'ABCDEFGH');
          },
        );

        blocTest<MarketBloc, MarketState>(
          'omits the curation share slug when this device recorded no '
          'curation view for the mint',
          setUp: () {
            when(mockApiV2.buyFixedPriceTx(any)).thenAnswer(
              (_) async => ApiResponse<BuyFixedPriceTxResponse>(
                result: BuyFixedPriceTxResponse(tx: testTransactionBase64),
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.oneOfOne,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>(),
          ],
          verify: (_) {
            final req =
                verify(mockApiV2.buyFixedPriceTx(captureAny)).captured.single
                    as BuyFixedPriceTxRequest;
            // An unattributed buy must carry no slug at all — a placeholder
            // would be minted into a public on-chain memo and, worse, could
            // resolve to a real curation.
            expect(req.curationShareSlug, isNull);
          },
        );

        blocTest<MarketBloc, MarketState>(
          'stamps the recorded curation share slug on the v2 edition buy too',
          setUp: () {
            when(
              mockCurationAttribution.shareSlugFor(testMintAccount),
            ).thenReturn('ABCDEFGH');
            when(mockApiV2.buyEditionTx(any)).thenAnswer(
              (_) async => BuyEditionTxsResponse(
                result: [
                  BuyEditionTxItem(
                    mintAccount: testMintAccount,
                    tx: testTransactionBase64,
                  ),
                ],
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.limitedEdition,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>(),
          ],
          verify: (_) {
            final req =
                verify(mockApiV2.buyEditionTx(captureAny)).captured.single
                    as BuyEditionTxsRequest;
            expect(req.curationShareSlug, 'ABCDEFGH');
          },
        );

        blocTest<MarketBloc, MarketState>(
          'carries maxPrice into the v1 edition fallback too — an '
          'off-chain-Merkle-gated SYOP listing is a case v2 defers',
          setUp: () {
            when(mockApiV2.buyEditionTx(any)).thenThrow(
              DioException(
                requestOptions: RequestOptions(
                  path: '/tx/fixed-price/buy-edition',
                ),
                response: Response(
                  requestOptions: RequestOptions(
                    path: '/tx/fixed-price/buy-edition',
                  ),
                  statusCode: 400,
                  data: const {
                    'error': {'message': 'User is not whitelisted'},
                  },
                ),
              ),
            );
            when(mockApi.getBuyEditionTxs(any)).thenAnswer(
              (_) async => ApiResponse<List<BuyEditionTx>>(
                result: [
                  BuyEditionTx(
                    mintAccount: testMintAccount,
                    tx: testTransactionBase64,
                  ),
                ],
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.limitedEdition,
              // 25 USDC at 6 decimals.
              pricePerUnit: MarketPrice(
                rawAmount: 25000000,
                currencyMint: usdcMint,
              ),
              buyerSetsPrice: true,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>(),
          ],
          verify: (_) {
            final req =
                verify(mockApi.getBuyEditionTxs(captureAny)).captured.single
                    as GetBuyEditionTxsRequest;
            expect(req.maxPrice, 25000000);
          },
        );

        blocTest<MarketBloc, MarketState>(
          'refuses a SYOP buy with no entered price at all — the one refusal',
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            // No `pricePerUnit` — what an empty price input would produce.
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.limitedEdition,
              buyerSetsPrice: true,
            ),
          ),
          expect: () => [
            isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>(),
          ],
          verify: (_) {
            // The critical assertion: no transaction is ever requested, so no
            // 0-value purchase can be signed.
            verifyNever(mockApiV2.buyEditionTx(any));
            verifyNever(mockApi.getBuyEditionTxs(any));
            verifyNever(mockApiV2.buyFixedPriceTx(any));
          },
        );

        blocTest<MarketBloc, MarketState>(
          'allows a SYOP 1/1 buy the buyer explicitly priced at 0, sending '
          'maxPrice: 0 rather than refusing',
          setUp: () {
            when(mockApiV2.buyFixedPriceTx(any)).thenAnswer(
              (_) async => ApiResponse<BuyFixedPriceTxResponse>(
                result: BuyFixedPriceTxResponse(tx: testTransactionBase64),
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.oneOfOne,
              pricePerUnit: MarketPrice(rawAmount: 0, currencyMint: solMint),
              buyerSetsPrice: true,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>(),
          ],
          verify: (_) {
            // `0`, not null: the refusal is reserved for an absent price, so a
            // deliberate 0 must reach the wire as 0. Sending null here would be
            // indistinguishable from a fixed-price buy and let the backend's
            // `unwrap_or(listing.price)` decide instead of the buyer.
            final req =
                verify(mockApiV2.buyFixedPriceTx(captureAny)).captured.single
                    as BuyFixedPriceTxRequest;
            expect(req.maxPrice, 0);
          },
        );

        // A fixed-price buy carries the displayed (indexed) price as a
        // ceiling. Without one the backend filled at whatever `listing.price`
        // read at build time, so a seller raising the price inside that window
        // was charged silently to the buyer — the sheet said one number and
        // the wallet paid another. `maxPrice` is a slippage guard, not the
        // amount charged: the fill still uses `listing.price` and simply fails
        // if it exceeds the ceiling. Webapp parity: `useBuyNow` passes
        // `maxPrice: price.toNumber()`.
        blocTest<MarketBloc, MarketState>(
          'a fixed-price 1/1 buy sends the displayed price as a maxPrice '
          'ceiling, so a price raised behind the indexer cannot overcharge',
          setUp: () {
            when(mockApiV2.buyFixedPriceTx(any)).thenAnswer(
              (_) async => ApiResponse<BuyFixedPriceTxResponse>(
                result: BuyFixedPriceTxResponse(tx: testTransactionBase64),
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.oneOfOne,
              pricePerUnit: enteredPrice,
            ),
          ),
          verify: (_) {
            final req =
                verify(mockApiV2.buyFixedPriceTx(captureAny)).captured.single
                    as BuyFixedPriceTxRequest;
            expect(req.maxPrice, 2500000000);
          },
        );

        blocTest<MarketBloc, MarketState>(
          'a fixed-price edition buy carries the same ceiling, per print',
          setUp: () {
            when(mockApiV2.buyEditionTx(any)).thenAnswer(
              (_) async => BuyEditionTxsResponse(
                result: [
                  BuyEditionTxItem(
                    mintAccount: testMintAccount,
                    tx: testTransactionBase64,
                  ),
                ],
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.limitedEdition,
              pricePerUnit: enteredPrice,
            ),
          ),
          verify: (_) {
            final req =
                verify(mockApiV2.buyEditionTx(captureAny)).captured.single
                    as BuyEditionTxsRequest;
            expect(req.maxPrice, 2500000000);
          },
        );

        blocTest<MarketBloc, MarketState>(
          'a non-SYOP buy with no known price sends NO maxPrice — the caller '
          'null-coalesces a missing price to 0, and a 0 ceiling would refuse '
          'every paid listing',
          setUp: () {
            when(mockApiV2.buyFixedPriceTx(any)).thenAnswer(
              (_) async => ApiResponse<BuyFixedPriceTxResponse>(
                result: BuyFixedPriceTxResponse(tx: testTransactionBase64),
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) => bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.oneOfOne,
              pricePerUnit: MarketPrice(rawAmount: 0, currencyMint: solMint),
            ),
          ),
          verify: (_) {
            final req =
                verify(mockApiV2.buyFixedPriceTx(captureAny)).captured.single
                    as BuyFixedPriceTxRequest;
            expect(req.maxPrice, isNull);
          },
        );
      });
    });

    group('Burn event', () {
      // The bloc resolves the token standard via DAS to run the burn gate;
      // collection membership and print-edition parentage are resolved
      // on-chain by the builder, so no artwork-index read is involved. The
      // default stub here describes a 1/1 NFT — individual tests override the
      // DAS response to exercise other paths.
      DigitalAsset dasFor({
        TokenStandard standard = TokenStandard.nft,
        String owner = testWalletAddress,
        int supply = 0,
        String? updateAuthority,
        int? currentSize,
        bool hasMasterEditionPlugin = false,
      }) => DigitalAsset(
        id: testMintAccount,
        tokenStandard: standard,
        compressionFlags: 0,
        isMutable: true,
        frozen: false,
        supply: supply,
        freezeDelegateFrozen: false,
        permanentFreezeDelegateFrozen: false,
        hasMasterEditionPlugin: hasMasterEditionPlugin,
        owner: owner,
        updateAuthority: updateAuthority,
        currentSize: currentSize,
      );

      setUp(() {
        when(mockApiV2.getBurnTx(any)).thenAnswer(
          (_) async => ApiResponse<UnsignedTxResponse>(
            result: UnsignedTxResponse(tx: testTransactionBase64),
          ),
        );
      });

      blocTest<MarketBloc, MarketState>(
        'builds burn tx for a 1/1 NFT and sends authority+asset',
        setUp: () {
          when(
            mockDasApi.getAsset(
              testMintAccount,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer((_) async => dasFor());
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) =>
            bloc.add(const MarketEvent.burn(mintAccount: testMintAccount)),
        expect: () => [
          const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
              .having((s) => s.data.actionType, 'actionType', 'burn')
              .having((s) => s.data.mintAccount, 'mintAccount', testMintAccount)
              .having((s) => s.data.totalCost.rawAmount, 'rawAmount', 0)
              .having((s) => s.data.transactionsBase64, 'transactions', [
                testTransactionBase64,
              ]),
        ],
        verify: (_) {
          final req =
              verify(mockApiV2.getBurnTx(captureAny)).captured.single
                  as BurnTxRequest;
          // Wire-format rename — backend renamed `owner` to `authority`.
          // Guard against accidental regression.
          expect(req.authority, testWalletAddress);
          expect(req.asset, testMintAccount);
          expect(req.tokenStandard.value, 'nft');
          // Printed-edition parentage is resolved on-chain by the builder, so
          // the burn prepare must not pay for an artwork-index round trip.
          verifyNever(mockApi.getArtworkByMint(any));
        },
      );

      blocTest<MarketBloc, MarketState>(
        'builds a core-collection burn without an index lookup',
        setUp: () {
          when(
            mockDasApi.getAsset(
              testMintAccount,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer(
            // The burn gate requires the update authority for Core
            // Collections (there's no token holder), so the fixture
            // must model it or the pre-flight check refuses the burn.
            (_) async => dasFor(
              standard: TokenStandard.coreCollection,
              updateAuthority: testWalletAddress,
            ),
          );
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) =>
            bloc.add(const MarketEvent.burn(mintAccount: testMintAccount)),
        expect: () => [
          const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>(),
        ],
        verify: (_) {
          final req =
              verify(mockApiV2.getBurnTx(captureAny)).captured.single
                  as BurnTxRequest;
          expect(req.tokenStandard.value, 'core-collection');
          // The route treats the asset itself as the collection, and resolves
          // membership on-chain — no index lookup on any Core path.
          verifyNever(mockApi.getArtworkByMint(any));
        },
      );

      blocTest<MarketBloc, MarketState>(
        'isCollection skips the print-edition lookup for legacy collection '
        'NFTs — they are not in the artwork index, so getArtworkByMint '
        'would 404 and fail the whole burn prepare',
        setUp: () {
          when(
            mockDasApi.getAsset(
              testMintAccount,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer((_) async => dasFor());
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) => bloc.add(
          const MarketEvent.burn(
            mintAccount: testMintAccount,
            isCollection: true,
          ),
        ),
        expect: () => [
          const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>(),
        ],
        verify: (_) {
          final req =
              verify(mockApiV2.getBurnTx(captureAny)).captured.single
                  as BurnTxRequest;
          expect(req.tokenStandard.value, 'nft');
          verifyNever(mockApi.getArtworkByMint(any));
        },
      );

      // `_onBurn` runs TWO gates: this bloc's own `supported` set, and
      // `ArtworkPermissionService.canBurnAsset` right behind it. They must
      // agree, and for cNFTs they did not: `canBurnAsset` allows a cNFT its
      // owner holds (the v2 route has dispatched `TokenStandard::Cnft` to
      // `build_cnft_burn_ixs` all along), while the allowlist here omitted it
      // — so the artwork sheet offered Burn and the tap died on
      // "Burning is not supported for this asset type." A cNFT burn needs
      // nothing extra on the wire: the leaf, its Merkle proof and (V2) its
      // collection are resolved server-side from the same
      // `{authority, asset, tokenStandard}` body every other standard sends.
      for (final standard in [TokenStandard.cnft, TokenStandard.cnftV2]) {
        blocTest<MarketBloc, MarketState>(
          'builds a ${standard.name} burn instead of refusing it — the allowlist must not '
          'veto a standard canBurnAsset and the v2 route both accept',
          setUp: () {
            when(
              mockDasApi.getAsset(
                testMintAccount,
                forceRefresh: anyNamed('forceRefresh'),
              ),
            ).thenAnswer((_) async => dasFor(standard: standard));
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) =>
              bloc.add(const MarketEvent.burn(mintAccount: testMintAccount)),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
                .having((s) => s.data.actionType, 'actionType', 'burn')
                .having(
                  (s) => s.data.mintAccount,
                  'mintAccount',
                  testMintAccount,
                )
                .having((s) => s.data.transactionsBase64, 'transactions', [
                  testTransactionBase64,
                ]),
          ],
          verify: (_) {
            final req =
                verify(mockApiV2.getBurnTx(captureAny)).captured.single
                    as BurnTxRequest;
            expect(req.authority, testWalletAddress);
            expect(req.asset, testMintAccount);
            // V1 leaves keep their original wire value; v2 uses cnft-v2.
            expect(req.tokenStandard.value, standard.wireValue);
            // Leaf / proof / collection are the server's job; a cNFT burn pays
            // for no extra client-side lookup.
            verifyNever(mockApi.getArtworkByMint(any));
          },
        );
      }

      blocTest<MarketBloc, MarketState>(
        'still refuses a standard the burn route cannot build (objkt) '
        'without hitting the API — the allowlist mirrors what '
        '/v3/tx/assets/burn accepts, so a guaranteed 400 never leaves the '
        'device',
        setUp: () {
          when(
            mockDasApi.getAsset(
              testMintAccount,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer((_) async => dasFor(standard: TokenStandard.objkt));
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) =>
            bloc.add(const MarketEvent.burn(mintAccount: testMintAccount)),
        expect: () => [
          const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
          isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>().having(
            (e) => e.failure.message,
            'message',
            contains('not supported'),
          ),
        ],
        verify: (_) {
          verifyNever(mockApiV2.getBurnTx(any));
        },
      );

      blocTest<MarketBloc, MarketState>(
        'refuses to prepare a burn of a non-empty Core collection — '
        'mpl-core rejects it on-chain (CollectionMustBeEmpty), so the '
        'pre-flight gate must fail cleanly instead of surfacing a raw '
        'simulation error later (webapp BurnModal parity)',
        setUp: () {
          when(
            mockDasApi.getAsset(
              testMintAccount,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer(
            (_) async => dasFor(
              standard: TokenStandard.coreCollection,
              updateAuthority: testWalletAddress,
              currentSize: 3,
            ),
          );
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) => bloc.add(
          const MarketEvent.burn(
            mintAccount: testMintAccount,
            isCollection: true,
          ),
        ),
        expect: () => [
          const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
          isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>().having(
            (e) => e.failure.message,
            'message',
            contains('cannot burn this collection'),
          ),
        ],
        verify: (_) {
          verifyNever(mockApiV2.getBurnTx(any));
        },
      );

      blocTest<MarketBloc, MarketState>(
        'printed Core master editions get the webapp\'s specific refusal '
        'copy — the collection is non-empty because prints exist, and '
        '"you cannot burn this" alone would read as a bug to the artist',
        setUp: () {
          when(
            mockDasApi.getAsset(
              testMintAccount,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer(
            (_) async => dasFor(
              standard: TokenStandard.coreCollection,
              updateAuthority: testWalletAddress,
              currentSize: 5,
              hasMasterEditionPlugin: true,
            ),
          );
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) =>
            bloc.add(const MarketEvent.burn(mintAccount: testMintAccount)),
        expect: () => [
          const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
          isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>().having(
            (e) => e.failure.message,
            'message',
            contains('editions have already been printed'),
          ),
        ],
        verify: (_) {
          verifyNever(mockApiV2.getBurnTx(any));
        },
      );

      blocTest<MarketBloc, MarketState>(
        'surfaces error when no wallet is connected',
        setUp: () {
          when(mockAuthService.currentAddress).thenReturn(null);
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) =>
            bloc.add(const MarketEvent.burn(mintAccount: testMintAccount)),
        expect: () => [
          const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
          isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>().having(
            (e) => e.failure.message,
            'message',
            contains('No wallet connected'),
          ),
        ],
        verify: (_) {
          verifyNever(
            mockDasApi.getAsset(any, forceRefresh: anyNamed('forceRefresh')),
          );
        },
      );
    });

    group('Accept offer event', () {
      // The accept flow's on-chain split is decided by `disablePrimarySplit`.
      // Default is TRUE (webapp's AcceptNftOfferModal): a primary sale is split
      // like a secondary one, seller keeps the remainder. The confirmation
      // sheet's toggle re-dispatches with an explicit value to change that.
      const buyer = 'GpXqzXk1sxK5EjS3zC9tYqQ5m2m5aVw8yD8u6c9WcQ2k';
      const acceptAmount = MarketPrice(
        rawAmount: 1000000000,
        currencyMint: solMint,
      );
      // A non-native (USDC) offer whose associated-token-account resolution is
      // stubbed to fail, so `_resolveProceedsInputs` returns nulls and the
      // toggle re-prepare's simulation takes the simple `simulateWithDelta`
      // path instead of the settle-inspection path — keeps these race/revert
      // tests focused on the re-prepare lifecycle, not the proceeds maths.
      const acceptAmountUsdc = MarketPrice(
        rawAmount: 25_000_000,
        currencyMint: usdcMint,
      );

      /// Minimum asset shape that clears the eligibility gate: held by the
      /// connected seller, unfrozen, no royalty creators (so the direct-
      /// proceeds toggle resolves hidden and these tests stay focused on the
      /// request/lifecycle behavior they were written for).
      const eligibleAsset = DigitalAsset(
        id: testMintAccount,
        tokenStandard: TokenStandard.nft,
        isMutable: true,
        frozen: false,
        supply: 0,
        freezeDelegateFrozen: false,
        permanentFreezeDelegateFrozen: false,
        hasMasterEditionPlugin: false,
        owner: testWalletAddress,
      );

      /// Same asset, frozen — the state a mallow buy-now listing leaves the
      /// token in.
      const frozenAsset = DigitalAsset(
        id: testMintAccount,
        tokenStandard: TokenStandard.nft,
        isMutable: true,
        frozen: true,
        supply: 0,
        freezeDelegateFrozen: false,
        permanentFreezeDelegateFrozen: false,
        hasMasterEditionPlugin: false,
        owner: testWalletAddress,
      );

      /// A plain pNFT sitting in the seller's wallet. `frozen: true` is not a
      /// listing here — Token Metadata freezes every pNFT token account for
      /// life to enforce the programmable rules — and `delegated: false` says
      /// nobody else holds it.
      const plainPnftAsset = DigitalAsset(
        id: testMintAccount,
        tokenStandard: TokenStandard.pnft,
        isMutable: true,
        frozen: true,
        supply: 0,
        freezeDelegateFrozen: false,
        permanentFreezeDelegateFrozen: false,
        hasMasterEditionPlugin: false,
        owner: testWalletAddress,
      );

      late Completer<void> releaseBuildA;

      MarketBloc buildBloc() => MarketBloc(
        mockApi,
        mockApiV2,
        mockWalletManager,
        mockRpcService,
        mockAuthService,
        mockDasApi,
        makeFlow(),
        mockPriceService,
        const FeeConfig(),
        mockMarketplaceConfig,
        mockMarketAccounts,
        mockCurationAttribution,
      );

      group('Bubblegum v2 listed offer acceptance', () {
        const escrow = 'PdA11111111111111111111111111111111111111111';
        for (final scenario in [
          (sellerMatches: true, ownerMatches: true),
          (sellerMatches: false, ownerMatches: true),
          (sellerMatches: true, ownerMatches: false),
        ]) {
          blocTest<MarketBloc, MarketState>(
            'v2 escrow verification $scenario',
            setUp: () {
              when(
                mockDasApi.getAsset(
                  testMintAccount,
                  forceRefresh: anyNamed('forceRefresh'),
                ),
              ).thenAnswer(
                (_) async => DigitalAsset.fromJson({
                  'id': testMintAccount,
                  'interface': 'MplBubblegumV2',
                  'compression': {'compressed': true, 'flags': 0},
                  'ownership': {
                    'owner': scenario.ownerMatches ? escrow : buyer,
                  },
                }),
              );
              when(mockMarketAccounts.readListing(testMintAccount)).thenAnswer(
                (_) async => presentRead({
                  'pubkey': escrow,
                  'accountType': 'listing',
                  'seller': scenario.sellerMatches ? testWalletAddress : buyer,
                }),
              );
              when(mockApiV2.acceptOfferTx(any)).thenAnswer(
                (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
                  result: UnsignedTxWithSetupResponse(
                    tx: testTransactionBase64,
                  ),
                ),
              );
            },
            build: buildBloc,
            act: (bloc) => bloc.add(
              const MarketEvent.acceptOffer(
                mintAccount: testMintAccount,
                buyer: buyer,
                amount: acceptAmount,
              ),
            ),
            expect: () => [
              const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
              isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>().having(
                (s) => s.failure.message,
                'reason',
                contains('Cancel the listing'),
              ),
            ],
            verify: (_) {
              verifyNever(mockApiV2.acceptOfferTx(any));
            },
          );
        }
      });

      for (final iface in ['MplBubblegumV1', 'MplBubblegumV2']) {
        blocTest<MarketBloc, MarketState>(
          'compressed listing read failure $iface prompts retry before acceptance',
          setUp: () {
            when(
              mockDasApi.getAsset(
                testMintAccount,
                forceRefresh: anyNamed('forceRefresh'),
              ),
            ).thenAnswer(
              (_) async => DigitalAsset.fromJson({
                'id': testMintAccount,
                'interface': iface,
                'compression': {'compressed': true, 'flags': 0},
                'ownership': {'owner': 'listingPda'},
              }),
            );
            when(mockMarketAccounts.readListing(testMintAccount)).thenAnswer(
              (_) async => (
                status: OnChainReadStatus.unknown,
                account: null,
                pda: 'listingPda',
                viewSlot: null,
              ),
            );
          },
          build: buildBloc,
          act: (bloc) => bloc.add(
            const MarketEvent.acceptOffer(
              mintAccount: testMintAccount,
              buyer: buyer,
              amount: acceptAmount,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>().having(
              (s) => s.failure.message,
              'reason',
              contains('Try again'),
            ),
          ],
          verify: (_) => verifyNever(mockApiV2.acceptOfferTx(any)),
        );
      }

      group('Bubblegum v2 accept eligibility', () {
        const parentMint = 'coreCollection';
        DigitalAsset v2({int flags = 0}) => DigitalAsset.fromJson({
          'id': testMintAccount,
          'interface': 'MplBubblegumV2',
          'compression': {'compressed': true, 'flags': flags},
          'ownership': {'owner': testWalletAddress},
          'grouping': [
            {'group_key': 'collection', 'group_value': parentMint},
          ],
        });
        for (final restriction in [
          'eligible',
          'flags',
          'permanent_freeze_delegate',
          'permanent_transfer_delegate',
          'permanent_burn_delegate',
          'collectionUnavailable',
          'collectionUnavailableAsync',
        ]) {
          final eligible = restriction == 'eligible';
          blocTest<MarketBloc, MarketState>(
            'v2 accept $restriction is gated before the builder',
            setUp: () {
              when(
                mockDasApi.getAsset(
                  testMintAccount,
                  forceRefresh: anyNamed('forceRefresh'),
                ),
              ).thenAnswer(
                (_) async => v2(flags: restriction == 'flags' ? 4 : 0),
              );
              if (restriction == 'collectionUnavailableAsync') {
                when(
                  mockDasApi.getAsset(
                    parentMint,
                    forceRefresh: anyNamed('forceRefresh'),
                  ),
                ).thenAnswer((_) async => throw Exception('unavailable'));
              } else if (restriction == 'collectionUnavailable') {
                when(
                  mockDasApi.getAsset(
                    parentMint,
                    forceRefresh: anyNamed('forceRefresh'),
                  ),
                ).thenThrow(Exception('unavailable'));
              } else {
                when(
                  mockDasApi.getAsset(
                    parentMint,
                    forceRefresh: anyNamed('forceRefresh'),
                  ),
                ).thenAnswer(
                  (_) async => DigitalAsset.fromJson({
                    'id': parentMint,
                    'interface': 'MplCoreCollection',
                    'plugins': {
                      if (restriction.startsWith('permanent'))
                        restriction: {
                          'data': {'frozen': false},
                        },
                    },
                  }),
                );
              }
              when(mockApiV2.acceptOfferTx(any)).thenAnswer(
                (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
                  result: UnsignedTxWithSetupResponse(
                    tx: testTransactionBase64,
                  ),
                ),
              );
            },
            build: buildBloc,
            act: (bloc) => bloc.add(
              const MarketEvent.acceptOffer(
                mintAccount: testMintAccount,
                buyer: buyer,
                amount: acceptAmount,
              ),
            ),
            expect: () => [
              const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
              if (eligible)
                isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
              else
                isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>().having(
                  (s) => s.failure.message,
                  'reason',
                  restriction.startsWith('collectionUnavailable')
                      ? contains('try again')
                      : contains('transfer restrictions'),
                ),
            ],
            verify: (_) {
              verify(
                mockDasApi.getAsset(
                  parentMint,
                  forceRefresh: anyNamed('forceRefresh'),
                ),
              ).called(1);
              if (eligible) {
                verify(mockApiV2.acceptOfferTx(any)).called(1);
              } else {
                verifyNever(mockApiV2.acceptOfferTx(any));
              }
            },
          );
        }
      });

      // Accepting an offer is irreversible and costs a signature, and both
      // hosts (artwork sheet + offers inbox) dispatch behind nothing but the
      // kill switch. The webapp refuses these states before signing; the
      // backend re-checks DAS ownership and the offer's buyer but NOT
      // buyer≠seller and NOT the frozen bit, so without this gate the user
      // signs a transaction that fails on-chain — or buys their own artwork
      // from themselves.
      // Events are handled concurrently, so "accept offer A, dismiss the
      // sheet, accept offer B" leaves A's work running under B's sheet. These
      // pin that nothing of A's survives B: not its arguments, not its
      // transaction, not its refusal.
      group('a second accept supersedes the first', () {
        const mintA = 'So11111111111111111111111111111111111111112';
        const mintB = testMintAccount;
        const buyerA = '4Nd1mBQtrMJVYVfKf2PJy9NZUZdTAsp7D4xWLs4gDB4T';
        const buyerB = buyer;
        const amountA = MarketPrice(
          rawAmount: 5000000000,
          currencyMint: solMint,
        );
        const amountB = acceptAmount;

        DigitalAsset ownedAsset(String id) => DigitalAsset(
          id: id,
          tokenStandard: TokenStandard.nft,
          isMutable: true,
          frozen: false,
          supply: 0,
          freezeDelegateFrozen: false,
          permanentFreezeDelegateFrozen: false,
          hasMasterEditionPlugin: false,
          owner: testWalletAddress,
        );

        const acceptA = MarketEvent.acceptOffer(
          mintAccount: mintA,
          buyer: buyerA,
          amount: amountA,
        );
        const acceptB = MarketEvent.acceptOffer(
          mintAccount: mintB,
          buyer: buyerB,
          amount: amountB,
        );

        /// The requests the backend was asked to build, in order.
        late List<AcceptOfferTxRequest> built;

        /// Answers each build with a transaction named after its buyer, after
        /// [hold] (when given for that buyer) completes.
        void stubBuilds({Map<String, Completer<void>> hold = const {}}) {
          built = [];
          when(mockApiV2.acceptOfferTx(any)).thenAnswer((invocation) async {
            final request =
                invocation.positionalArguments.single as AcceptOfferTxRequest;
            built.add(request);
            await hold[request.buyer]?.future;
            return ApiResponse<UnsignedTxWithSetupResponse>(
              result: UnsignedTxWithSetupResponse(tx: 'tx-${request.buyer}'),
            );
          });
        }

        Matcher readyWithB() =>
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
                .having((s) => s.data.mintAccount, 'mint', mintB)
                .having((s) => s.data.totalCost, 'amount', amountB)
                .having((s) => s.data.transactionsBase64, 'transactions', [
                  'tx-$buyerB',
                ]);

        Future<void> settle() =>
            Future<void>.delayed(const Duration(milliseconds: 50));

        late Completer<DigitalAsset> gateA;

        setUp(() {
          gateA = Completer<DigitalAsset>();
          when(
            mockDasApi.getAsset(mintA, forceRefresh: anyNamed('forceRefresh')),
          ).thenAnswer((_) => gateA.future);
          when(
            mockDasApi.getAsset(mintB, forceRefresh: anyNamed('forceRefresh')),
          ).thenAnswer((_) async => ownedAsset(mintB));
        });

        blocTest<MarketBloc, MarketState>(
          'the gate of A answering after B is ready prepares nothing: the '
          'ready state holds B, and only B was ever built',
          setUp: stubBuilds,
          build: buildBloc,
          act: (bloc) async {
            bloc.add(acceptA);
            bloc.add(acceptB);
            await settle();
            // B is ready. Now A's gate answers, and A is eligible.
            gateA.complete(ownedAsset(mintA));
            await settle();
          },
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            readyWithB(),
          ],
          verify: (bloc) {
            expect(built, hasLength(1));
            expect(built.single.buyer, buyerB);
            expect(built.single.asset, mintB);
            expect(bloc.state, readyWithB());
          },
        );

        blocTest<MarketBloc, MarketState>(
          'a toggle after the late gate of A still rebuilds B',
          setUp: stubBuilds,
          build: buildBloc,
          act: (bloc) async {
            bloc.add(acceptA);
            bloc.add(acceptB);
            await settle();
            gateA.complete(ownedAsset(mintA));
            await settle();
            bloc.add(
              const MarketEvent.setAcceptOfferSplit(disablePrimarySplit: false),
            );
            await settle();
          },
          verify: (bloc) {
            expect(
              [for (final request in built) request.buyer],
              [buyerB, buyerB],
            );
            expect(
              [for (final request in built) request.asset],
              [mintB, mintB],
            );
            expect(bloc.state, readyWithB());
          },
        );

        blocTest<MarketBloc, MarketState>(
          'a late refusal of A does not fail the flow B owns',
          setUp: stubBuilds,
          build: buildBloc,
          act: (bloc) async {
            bloc.add(acceptA);
            bloc.add(acceptB);
            await settle();
            // A turns out to be held by someone else: a refusal, for A.
            gateA.complete(
              const DigitalAsset(
                id: mintA,
                tokenStandard: TokenStandard.nft,
                isMutable: true,
                frozen: false,
                supply: 0,
                freezeDelegateFrozen: false,
                permanentFreezeDelegateFrozen: false,
                hasMasterEditionPlugin: false,
                owner: buyerA,
              ),
            );
            await settle();
          },
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            readyWithB(),
          ],
        );

        blocTest<MarketBloc, MarketState>(
          'a late lookup failure of A does not fail the flow B owns',
          setUp: () {
            stubBuilds();
            // Create the failing Completer inside the blocTest error zone so
            // `completeError` propagates into `Result.guard` rather than being
            // rejected at the zone boundary.
            when(
              mockDasApi.getAsset(
                mintA,
                forceRefresh: anyNamed('forceRefresh'),
              ),
            ).thenAnswer((_) => (gateA = Completer<DigitalAsset>()).future);
          },
          build: buildBloc,
          act: (bloc) async {
            bloc.add(acceptA);
            bloc.add(acceptB);
            await settle();
            gateA.completeError(Exception('DAS unavailable'));
            await settle();
          },
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            readyWithB(),
          ],
        );

        blocTest<MarketBloc, MarketState>(
          'a build of A that answers after B is ready is dropped',
          setUp: () {
            // A passes its gate at once; its build is what answers late.
            gateA.complete(ownedAsset(mintA));
            releaseBuildA = Completer<void>();
            stubBuilds(hold: {buyerA: releaseBuildA});
          },
          build: buildBloc,
          act: (bloc) async {
            bloc.add(acceptA);
            await settle();
            bloc.add(acceptB);
            await settle();
            releaseBuildA.complete();
            await settle();
          },
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            readyWithB(),
          ],
          verify: (bloc) {
            expect(
              [for (final request in built) request.buyer],
              [buyerA, buyerB],
              reason: 'A was asked for before B, and never after',
            );
            expect(bloc.state, readyWithB());
          },
        );

        blocTest<MarketBloc, MarketState>(
          'a toggle before the gate has passed prepares nothing',
          setUp: stubBuilds,
          build: buildBloc,
          act: (bloc) async {
            bloc.add(acceptA);
            bloc.add(
              const MarketEvent.setAcceptOfferSplit(disablePrimarySplit: false),
            );
            await settle();
          },
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
          ],
          verify: (_) => expect(built, isEmpty),
        );

        blocTest<MarketBloc, MarketState>(
          'reset cancels an in-flight accept gate so A never surfaces over idle',
          setUp: stubBuilds,
          build: buildBloc,
          act: (bloc) async {
            bloc.add(acceptA);
            await settle();
            bloc.add(const MarketEvent.reset());
            await settle();
            gateA.complete(ownedAsset(mintA));
            await settle();
          },
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            const TxFlowIdle<MarketPrepData, MarketSuccessData>(),
          ],
          verify: (_) => expect(built, isEmpty),
        );

        test(
          'superseded prepare failure leaves the newer prepare tracker intact',
          () async {
            final flow = makeFlow();
            final tracker = StaleTxTracker<List<String>>();
            final sinkA = txFlowSink<String, String>((_) {});
            final sinkB = txFlowSink<String, String>((_) {});
            var gen = 0;

            final releaseA = Completer<void>();
            final genA = ++gen;
            final prepA = flow.prepare<String, String>(
              sink: sinkA,
              tracker: tracker,
              isCurrent: () => genA == gen,
              build: (_) async {
                await releaseA.future;
                throw StateError('superseded');
              },
              toPrep: (txs, _) => txs.single,
              errorPrefix: 'A',
            );

            final genB = ++gen;
            await flow.prepare<String, String>(
              sink: sinkB,
              tracker: tracker,
              isCurrent: () => genB == gen,
              build: (_) async => ['tx-B'],
              toPrep: (txs, _) => txs.single,
              errorPrefix: 'B',
            );

            // A fails late after B populated the tracker.
            releaseA.complete();
            await prepA;

            // B's rebuild closure must still be tracked for stale-blockhash recovery.
            expect(await tracker.rebuildNow(), ['tx-B']);
          },
        );
      });

      group('eligibility gate', () {
        blocTest<MarketBloc, MarketState>(
          'refuses accepting your own offer without building a tx — the '
          'backend never checks buyer != seller',
          setUp: () {
            when(
              mockDasApi.getAsset(
                testMintAccount,
                forceRefresh: anyNamed('forceRefresh'),
              ),
            ).thenAnswer((_) async => eligibleAsset);
          },
          build: buildBloc,
          act: (bloc) => bloc.add(
            const MarketEvent.acceptOffer(
              mintAccount: testMintAccount,
              // The connected wallet is both the holder and the bidder.
              buyer: testWalletAddress,
              amount: acceptAmount,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>().having(
              (s) => s.failure.message,
              'message',
              'Cannot accept your own offer',
            ),
          ],
          verify: (_) => verifyNever(mockApiV2.acceptOfferTx(any)),
        );

        blocTest<MarketBloc, MarketState>(
          'refuses a frozen artwork with no mallow listing to delist — the '
          'accept instruction cannot move a frozen token',
          setUp: () {
            when(
              mockDasApi.getAsset(
                testMintAccount,
                forceRefresh: anyNamed('forceRefresh'),
              ),
            ).thenAnswer((_) async => frozenAsset);
          },
          build: buildBloc,
          act: (bloc) => bloc.add(
            const MarketEvent.acceptOffer(
              mintAccount: testMintAccount,
              buyer: buyer,
              amount: acceptAmount,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>().having(
              (s) => s.failure.message,
              'message',
              'This artwork is frozen',
            ),
          ],
          verify: (_) => verifyNever(mockApiV2.acceptOfferTx(any)),
        );

        // The legitimate frozen case. A mallow buy-now listing freezes the
        // token in the seller's wallet and the accept tx delists in the same
        // sequence — refusing here would break accepting an offer on a listed
        // artwork, which is the most common accept there is.
        blocTest<MarketBloc, MarketState>(
          'allows a frozen artwork that carries a mallow listing',
          setUp: () {
            when(
              mockDasApi.getAsset(
                testMintAccount,
                forceRefresh: anyNamed('forceRefresh'),
              ),
            ).thenAnswer((_) async => frozenAsset);
            when(mockMarketAccounts.readListing(any)).thenAnswer(
              (_) async => presentRead(const {
                'pubkey': 'PdA11111111111111111111111111111111111111111',
                'accountType': 'listing',
                'price': '1000000000',
              }),
            );
            when(mockApiV2.acceptOfferTx(any)).thenAnswer(
              (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
                result: UnsignedTxWithSetupResponse(tx: testTransactionBase64),
              ),
            );
          },
          build: buildBloc,
          act: (bloc) => bloc.add(
            const MarketEvent.acceptOffer(
              mintAccount: testMintAccount,
              buyer: buyer,
              amount: acceptAmount,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>(),
          ],
          verify: (_) => verify(mockApiV2.acceptOfferTx(any)).called(1),
        );

        // Every pNFT is frozen, so the frozen arm alone refused every offer on
        // an unlisted pNFT — the accept the seller most wants to make.
        blocTest<MarketBloc, MarketState>(
          'allows an unlisted pNFT, whose token account is frozen by the '
          'standard rather than by a listing',
          setUp: () {
            when(
              mockDasApi.getAsset(
                testMintAccount,
                forceRefresh: anyNamed('forceRefresh'),
              ),
            ).thenAnswer((_) async => plainPnftAsset);
            when(mockApiV2.acceptOfferTx(any)).thenAnswer(
              (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
                result: UnsignedTxWithSetupResponse(tx: testTransactionBase64),
              ),
            );
          },
          build: buildBloc,
          act: (bloc) => bloc.add(
            const MarketEvent.acceptOffer(
              mintAccount: testMintAccount,
              buyer: buyer,
              amount: acceptAmount,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>(),
          ],
          verify: (_) => verify(mockApiV2.acceptOfferTx(any)).called(1),
        );

        blocTest<MarketBloc, MarketState>(
          'still refuses a delegated pNFT with no mallow listing — a Sale or '
          'staking delegate really does stop the accept',
          setUp: () {
            when(
              mockDasApi.getAsset(
                testMintAccount,
                forceRefresh: anyNamed('forceRefresh'),
              ),
            ).thenAnswer(
              (_) async => const DigitalAsset(
                id: testMintAccount,
                tokenStandard: TokenStandard.pnft,
                isMutable: true,
                frozen: true,
                delegated: true,
                supply: 0,
                freezeDelegateFrozen: false,
                permanentFreezeDelegateFrozen: false,
                hasMasterEditionPlugin: false,
                owner: testWalletAddress,
              ),
            );
          },
          build: buildBloc,
          act: (bloc) => bloc.add(
            const MarketEvent.acceptOffer(
              mintAccount: testMintAccount,
              buyer: buyer,
              amount: acceptAmount,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>().having(
              (s) => s.failure.message,
              'message',
              'This artwork is frozen',
            ),
          ],
          verify: (_) => verifyNever(mockApiV2.acceptOfferTx(any)),
        );

        blocTest<MarketBloc, MarketState>(
          'refuses when a live auction on the artwork already carries a bid — '
          'accepting would sell it out from under the bidder',
          setUp: () {
            when(
              mockDasApi.getAsset(
                testMintAccount,
                forceRefresh: anyNamed('forceRefresh'),
              ),
            ).thenAnswer((_) async => eligibleAsset);
            when(mockMarketAccounts.readAuctionConfig(any)).thenAnswer(
              (_) async => presentRead(const {
                'pubkey': 'PdA11111111111111111111111111111111111111111',
                'accountType': 'auctionConfig',
                'highestBidAmount': '2000000000',
                'highestBidder': 'B1dDeR1111111111111111111111111111111111111',
              }),
            );
          },
          build: buildBloc,
          act: (bloc) => bloc.add(
            const MarketEvent.acceptOffer(
              mintAccount: testMintAccount,
              buyer: buyer,
              amount: acceptAmount,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>().having(
              (s) => s.failure.message,
              'message',
              contains('auction already has a bid'),
            ),
          ],
          verify: (_) => verifyNever(mockApiV2.acceptOfferTx(any)),
        );

        // An auction with no bid is still not acceptable — the artwork is
        // escrowed/committed to the auction, exactly as the webapp's
        // listing-type fallthrough decides.
        blocTest<MarketBloc, MarketState>(
          'refuses a bid-less auction on the listing type',
          setUp: () {
            when(
              mockDasApi.getAsset(
                testMintAccount,
                forceRefresh: anyNamed('forceRefresh'),
              ),
            ).thenAnswer((_) async => eligibleAsset);
            when(mockMarketAccounts.readAuctionConfig(any)).thenAnswer(
              (_) async => presentRead(const {
                'pubkey': 'PdA11111111111111111111111111111111111111111',
                'accountType': 'auctionConfig',
                'highestBidAmount': '0',
              }),
            );
          },
          build: buildBloc,
          act: (bloc) => bloc.add(
            const MarketEvent.acceptOffer(
              mintAccount: testMintAccount,
              buyer: buyer,
              amount: acceptAmount,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>().having(
              (s) => s.failure.message,
              'message',
              'Offers cannot be accepted on this listing',
            ),
          ],
          verify: (_) => verifyNever(mockApiV2.acceptOfferTx(any)),
        );

        blocTest<MarketBloc, MarketState>(
          'refuses when the connected wallet no longer holds the artwork',
          setUp: () {
            when(
              mockDasApi.getAsset(
                testMintAccount,
                forceRefresh: anyNamed('forceRefresh'),
              ),
            ).thenAnswer(
              (_) async => const DigitalAsset(
                id: testMintAccount,
                tokenStandard: TokenStandard.nft,
                isMutable: true,
                frozen: false,
                supply: 0,
                freezeDelegateFrozen: false,
                permanentFreezeDelegateFrozen: false,
                hasMasterEditionPlugin: false,
                owner: 'S0me0therH01der11111111111111111111111111',
              ),
            );
          },
          build: buildBloc,
          act: (bloc) => bloc.add(
            const MarketEvent.acceptOffer(
              mintAccount: testMintAccount,
              buyer: buyer,
              amount: acceptAmount,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>().having(
              (s) => s.failure.message,
              'message',
              "You don't own this artwork",
            ),
          ],
          verify: (_) => verifyNever(mockApiV2.acceptOfferTx(any)),
        );

        // An undetermined PDA read (transport/decode failure) must never
        // manufacture a refusal — the accept still has to be reachable on a
        // flaky network, and the backend re-validates anyway.
        blocTest<MarketBloc, MarketState>(
          'an undetermined listing read does not refuse a frozen artwork',
          setUp: () {
            when(
              mockDasApi.getAsset(
                testMintAccount,
                forceRefresh: anyNamed('forceRefresh'),
              ),
            ).thenAnswer((_) async => frozenAsset);
            when(mockMarketAccounts.readListing(any)).thenAnswer(
              (_) async => (
                status: OnChainReadStatus.unknown,
                account: null,
                pda: '',
                viewSlot: null,
              ),
            );
            when(mockApiV2.acceptOfferTx(any)).thenAnswer(
              (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
                result: UnsignedTxWithSetupResponse(tx: testTransactionBase64),
              ),
            );
          },
          build: buildBloc,
          act: (bloc) => bloc.add(
            const MarketEvent.acceptOffer(
              mintAccount: testMintAccount,
              buyer: buyer,
              amount: acceptAmount,
            ),
          ),
          expect: () => [
            const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
            isA<TxFlowReady<MarketPrepData, MarketSuccessData>>(),
          ],
          verify: (_) => verify(mockApiV2.acceptOfferTx(any)).called(1),
        );
      });

      // Accepting an offer on a compressed NFT can be compiled against an
      // address lookup table the chain does not have yet; `setupTx` creates it.
      // The executor signs/sends/CONFIRMS each tx before starting the next, so
      // the setup leading the batch is the confirmation barrier. Broadcast in
      // the other order, the accept names a table that does not exist and the
      // seller's sale fails on-chain with an error that reads like a bug.
      blocTest<MarketBloc, MarketState>(
        'an accept WITH setupTx puts it FIRST in the batch so the lookup table '
        'exists before the accept is broadcast',
        setUp: () {
          when(
            mockDasApi.getAsset(
              testMintAccount,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer((_) async => eligibleAsset);
          when(mockApiV2.acceptOfferTx(any)).thenAnswer(
            (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
              result: UnsignedTxWithSetupResponse(
                tx: testTransactionBase64,
                setupTx: setupTransactionBase64,
              ),
            ),
          );
        },
        build: buildBloc,
        act: (bloc) => bloc.add(
          const MarketEvent.acceptOffer(
            mintAccount: testMintAccount,
            buyer: buyer,
            amount: acceptAmount,
          ),
        ),
        expect: () => [
          const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
              .having((s) => s.data.transactionsBase64, 'transactionsBase64', [
                setupTransactionBase64,
                testTransactionBase64,
              ])
              // Without this the sheet's own simulate — and the toggle
              // re-prepare's, which the bloc fires itself — would inspect the
              // leading setup tx and quote the table's rent as the sale.
              .having((s) => s.data.hasSetupTx, 'hasSetupTx', isTrue),
        ],
      );

      blocTest<MarketBloc, MarketState>(
        'defaults enablePrimarySplit to false on the AcceptOfferTxRequest',
        setUp: () {
          when(mockApiV2.acceptOfferTx(any)).thenAnswer(
            (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
              result: UnsignedTxWithSetupResponse(tx: testTransactionBase64),
            ),
          );
          // Gate lookup — irrelevant to the request threading; the asset is
          // eligible and carries no creators, so the direct-proceeds toggle
          // resolves hidden.
          when(
            mockDasApi.getAsset(
              testMintAccount,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer((_) async => eligibleAsset);
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) => bloc.add(
          const MarketEvent.acceptOffer(
            mintAccount: testMintAccount,
            buyer: buyer,
            amount: acceptAmount,
          ),
        ),
        verify: (_) {
          final req =
              verify(mockApiV2.acceptOfferTx(captureAny)).captured.single
                  as AcceptOfferTxRequest;
          expect(req.enablePrimarySplit, isFalse);
          expect(req.buyer, buyer);
        },
      );

      blocTest<MarketBloc, MarketState>(
        'forwards an explicit disablePrimarySplit:false (toggle checked)',
        setUp: () {
          when(mockApiV2.acceptOfferTx(any)).thenAnswer(
            (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
              result: UnsignedTxWithSetupResponse(tx: testTransactionBase64),
            ),
          );
          when(
            mockDasApi.getAsset(
              testMintAccount,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer((_) async => eligibleAsset);
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) => bloc.add(
          const MarketEvent.acceptOffer(
            mintAccount: testMintAccount,
            buyer: buyer,
            amount: acceptAmount,
            disablePrimarySplit: false,
          ),
        ),
        verify: (_) {
          final req =
              verify(mockApiV2.acceptOfferTx(captureAny)).captured.single
                  as AcceptOfferTxRequest;
          expect(req.enablePrimarySplit, isTrue);
        },
      );

      // Critical race: from the instant a toggle is dispatched the flow is
      // locked (TxFlowPreparing emitted synchronously, before any await), so a
      // Confirm tap racing the toggle fails the `_onConfirmAndSign` ready guard
      // and can NOT sign/broadcast the pre-toggle tx — the money can't route
      // contrary to the checkbox the user just flipped.
      blocTest<MarketBloc, MarketState>(
        'a toggle locks the flow so an immediately-following confirmAndSign '
        'never signs the pre-toggle tx',
        setUp: () {
          when(mockApiV2.acceptOfferTx(any)).thenAnswer(
            (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
              result: UnsignedTxWithSetupResponse(tx: testTransactionBase64),
            ),
          );
          when(
            mockRpcService.resolveAssociatedTokenAccount(
              owner: anyNamed('owner'),
              mint: anyNamed('mint'),
            ),
          ).thenThrow(Exception('no ata'));
          when(
            mockRpcService.simulateWithDelta(
              address: anyNamed('address'),
              simulate: anyNamed('simulate'),
            ),
          ).thenAnswer(
            (_) async => const SimulationDelta(
              result: SimulationResult(success: true, unitsConsumed: 1),
            ),
          );
          // A working signer, so a leaked confirm would actually sign — the
          // test proves the guard stops it from ever getting that far.
          when(
            mockWalletManager.signCompiledTx(
              unsignedTx: anyNamed('unsignedTx'),
              additionalSigners: anyNamed('additionalSigners'),
            ),
          ).thenAnswer(
            (invocation) async =>
                invocation.namedArguments[#unsignedTx] as SignedTx,
          );
          when(
            mockDasApi.getAsset(
              testMintAccount,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer((_) async => eligibleAsset);
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) async {
          bloc.add(
            const MarketEvent.acceptOffer(
              mintAccount: testMintAccount,
              buyer: buyer,
              amount: acceptAmountUsdc,
            ),
          );
          // Let the initial prepare settle to a signable ready.
          await Future<void>.delayed(const Duration(milliseconds: 50));
          // Toggle, then try to confirm in the SAME synchronous frame — the
          // classic race. The toggle's synchronous TxFlowPreparing must win.
          bloc.add(
            const MarketEvent.setAcceptOfferSplit(disablePrimarySplit: false),
          );
          bloc.add(const MarketEvent.confirmAndSign());
          await Future<void>.delayed(const Duration(milliseconds: 50));
        },
        verify: (_) {
          verifyNever(
            mockWalletManager.signCompiledTx(
              unsignedTx: anyNamed('unsignedTx'),
              additionalSigners: anyNamed('additionalSigners'),
            ),
          );
        },
      );

      // A toggle re-prepare produces a fresh, unsimulated tx and no UI
      // dispatcher re-fires simulate on a re-prepare — so the bloc drives the
      // simulation itself, resolving the "You'll receive" breakdown after a
      // toggle instead of shimmering forever.
      blocTest<MarketBloc, MarketState>(
        'a toggle re-prepare re-simulates the rebuilt tx and flips the split',
        setUp: () {
          when(mockApiV2.acceptOfferTx(any)).thenAnswer(
            (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
              result: UnsignedTxWithSetupResponse(tx: testTransactionBase64),
            ),
          );
          when(
            mockRpcService.resolveAssociatedTokenAccount(
              owner: anyNamed('owner'),
              mint: anyNamed('mint'),
            ),
          ).thenThrow(Exception('no ata'));
          when(
            mockRpcService.simulateWithDelta(
              address: anyNamed('address'),
              simulate: anyNamed('simulate'),
            ),
          ).thenAnswer(
            (_) async => const SimulationDelta(
              result: SimulationResult(success: true, unitsConsumed: 42),
            ),
          );
          when(
            mockDasApi.getAsset(
              testMintAccount,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer((_) async => eligibleAsset);
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) async {
          bloc.add(
            const MarketEvent.acceptOffer(
              mintAccount: testMintAccount,
              buyer: buyer,
              amount: acceptAmountUsdc,
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 50));
          bloc.add(
            const MarketEvent.setAcceptOfferSplit(disablePrimarySplit: false),
          );
          await Future<void>.delayed(const Duration(milliseconds: 50));
        },
        verify: (bloc) {
          // Only the toggle triggers a simulation — the initial prepare defers
          // to the confirmation sheet's mount (not exercised in a bloc test).
          verify(
            mockRpcService.simulateWithDelta(
              address: anyNamed('address'),
              simulate: anyNamed('simulate'),
            ),
          ).called(1);
          final state = bloc.state;
          expect(state, isA<TxFlowReady<MarketPrepData, MarketSuccessData>>());
          final ready = state as TxFlowReady<MarketPrepData, MarketSuccessData>;
          expect(ready.data.simulationResult?.success, isTrue);
          // The rebuilt prep carries the flipped split.
          expect(ready.data.disablePrimarySplit, isFalse);
        },
      );

      // A display toggle must never lose an already-signable accept. When
      // the re-prepare build fails transiently the bloc reverts to the previous
      // ready (previous split + checkbox value) instead of emitting
      // TxFlowFailure — which the sheet's pre-confirm listener would treat as a
      // prepare failure and pop the whole sheet.
      blocTest<MarketBloc, MarketState>(
        'a failed toggle re-prepare reverts to the previous ready without '
        'emitting TxFlowFailure',
        setUp: () {
          var calls = 0;
          when(mockApiV2.acceptOfferTx(any)).thenAnswer((_) async {
            calls++;
            if (calls == 1) {
              return ApiResponse<UnsignedTxWithSetupResponse>(
                result: UnsignedTxWithSetupResponse(tx: testTransactionBase64),
              );
            }
            throw Exception('transient rebuild failure');
          });
          when(
            mockRpcService.resolveAssociatedTokenAccount(
              owner: anyNamed('owner'),
              mint: anyNamed('mint'),
            ),
          ).thenThrow(Exception('no ata'));
          when(
            mockDasApi.getAsset(
              testMintAccount,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer((_) async => eligibleAsset);
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) async {
          bloc.add(
            const MarketEvent.acceptOffer(
              mintAccount: testMintAccount,
              buyer: buyer,
              amount: acceptAmountUsdc,
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 50));
          bloc.add(
            const MarketEvent.setAcceptOfferSplit(disablePrimarySplit: false),
          );
          await Future<void>.delayed(const Duration(milliseconds: 50));
        },
        expect: () => [
          isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
          // Initial ready keeps the default split (true).
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>().having(
            (s) => s.data.disablePrimarySplit,
            'initial split',
            true,
          ),
          // Toggle locks the flow…
          isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
          // …then the rebuild fails and reverts to the SAME previous ready —
          // split still true (the flip to false is discarded), never a
          // TxFlowFailure that would pop the sheet.
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>().having(
            (s) => s.data.disablePrimarySplit,
            'reverted split',
            true,
          ),
        ],
      );

      // "You'll receive" is the only number an accept-offer sheet shows a
      // seller before an irreversible sale, and it was resolved *exclusively*
      // from a tx simulation — three RPC round-trips. When any of them failed
      // the amounts stayed null and the sheet shimmered indefinitely while
      // still offering Confirm. The webapp never simulates at all: it computes
      // the split arithmetically (`getProceedsSplits`). These pin that mobile
      // falls back to that same arithmetic when simulation cannot resolve the
      // payout; native creator rent is disclosed separately below.
      //
      // Fixture: a primary sale (`primarySaleHappened: false`) with no creator
      // shares, so `getProceedsSplits` reduces to the 5% primary marketplace
      // fee and 95% to the seller on a 1 SOL offer.
      group('proceeds fallback when the simulation cannot answer', () {
        void stubSimulateInputs() {
          when(mockApiV2.acceptOfferTx(any)).thenAnswer(
            (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
              result: UnsignedTxWithSetupResponse(tx: testTransactionBase64),
            ),
          );
          when(
            mockDasApi.getAsset(
              testMintAccount,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer((_) async => eligibleAsset);
        }

        blocTest<MarketBloc, MarketState>(
          'a simulation that runs but fails resolves the arithmetic split '
          'instead of shimmering forever',
          setUp: () {
            stubSimulateInputs();
            when(
              mockRpcService.getAccountLamportsForAddresses(any),
            ).thenAnswer((_) async => const {});
            when(
              mockRpcService.simulateEncodedTransaction(
                any,
                inspectAccounts: anyNamed('inspectAccounts'),
              ),
            ).thenAnswer(
              (_) async =>
                  const SimulationResult(success: false, error: 'blockhash'),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) async {
            bloc.add(
              const MarketEvent.acceptOffer(
                mintAccount: testMintAccount,
                buyer: buyer,
                amount: acceptAmount,
              ),
            );
            await Future<void>.delayed(const Duration(milliseconds: 50));
            bloc.add(const MarketEvent.simulate());
            await Future<void>.delayed(const Duration(milliseconds: 50));
          },
          verify: (bloc) {
            final state =
                bloc.state as TxFlowReady<MarketPrepData, MarketSuccessData>;
            final proceeds = state.data.settleProceeds!;
            expect(proceeds.isResolved, isTrue);
            // 5% primary marketplace fee, the rest to the seller.
            expect(proceeds.marketFeeRaw, 50000000);
            expect(proceeds.sellerEarningsRaw, 950000000);
            expect(proceeds.royaltiesToOthersRaw, 0);
            expect(proceeds.isEstimate, isFalse);
            expect(proceeds.creatorRentMayApply, isFalse);
            expect(state.data.isSimulating, isFalse);
          },
        );

        blocTest<MarketBloc, MarketState>(
          'an RPC that throws mid-simulation resolves the same fallback — the '
          'handler used to die with isSimulating still true',
          setUp: () {
            stubSimulateInputs();
            when(
              mockRpcService.getAccountLamportsForAddresses(any),
            ).thenThrow(Exception('rpc down'));
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) async {
            bloc.add(
              const MarketEvent.acceptOffer(
                mintAccount: testMintAccount,
                buyer: buyer,
                amount: acceptAmount,
              ),
            );
            await Future<void>.delayed(const Duration(milliseconds: 50));
            bloc.add(const MarketEvent.simulate());
            await Future<void>.delayed(const Duration(milliseconds: 50));
          },
          verify: (bloc) {
            final state =
                bloc.state as TxFlowReady<MarketPrepData, MarketSuccessData>;
            expect(state.data.isSimulating, isFalse);
            expect(state.data.settleProceeds!.sellerEarningsRaw, 950000000);
          },
        );

        blocTest<MarketBloc, MarketState>(
          'a simulation that DOES resolve still wins — it reflects the fee the '
          'program actually charges (discount tokens the client cannot see)',
          setUp: () {
            stubSimulateInputs();
            // Seller nets 0.9 SOL, fee account takes 0.02 — deliberately
            // different from the 0.95 / 0.05 the arithmetic would produce.
            when(
              mockRpcService.getAccountLamportsForAddresses(any),
            ).thenAnswer((_) async => const {});
            when(
              mockRpcService.simulateEncodedTransaction(
                any,
                inspectAccounts: anyNamed('inspectAccounts'),
              ),
            ).thenAnswer(
              (_) async => const SimulationResult(
                success: true,
                inspectedAccountLamports: {
                  testWalletAddress: 900000000,
                  kMallowFeeAddress: 20000000,
                },
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) async {
            bloc.add(
              const MarketEvent.acceptOffer(
                mintAccount: testMintAccount,
                buyer: buyer,
                amount: acceptAmount,
              ),
            );
            await Future<void>.delayed(const Duration(milliseconds: 50));
            bloc.add(const MarketEvent.simulate());
            await Future<void>.delayed(const Duration(milliseconds: 50));
          },
          verify: (bloc) {
            final state =
                bloc.state as TxFlowReady<MarketPrepData, MarketSuccessData>;
            final proceeds = state.data.settleProceeds!;
            // Seller earnings add the gas back (the seller is also the payer).
            expect(proceeds.sellerEarningsRaw, 900000000 + 5000);
            expect(proceeds.marketFeeRaw, 20000000);
          },
        );

        // A batch led by a lookup-table setup tx has nothing simulatable — the
        // first tx's lamport delta is the table's rent and the accept behind it
        // reads a table that does not exist yet. Skipping the simulation is
        // right; skipping the fallback with it is not, because "You'll receive"
        // is resolved from the simulation alone and would shimmer forever while
        // the seller is asked to confirm an irreversible sale.
        blocTest<MarketBloc, MarketState>(
          'a batch led by a setupTx skips the simulation but still resolves '
          'the arithmetic split, so the seller is never left shimmering',
          setUp: () {
            when(
              mockDasApi.getAsset(
                testMintAccount,
                forceRefresh: anyNamed('forceRefresh'),
              ),
            ).thenAnswer((_) async => eligibleAsset);
            when(mockApiV2.acceptOfferTx(any)).thenAnswer(
              (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
                result: UnsignedTxWithSetupResponse(
                  tx: testTransactionBase64,
                  setupTx: setupTransactionBase64,
                ),
              ),
            );
          },
          build: () => MarketBloc(
            mockApi,
            mockApiV2,
            mockWalletManager,
            mockRpcService,
            mockAuthService,
            mockDasApi,
            makeFlow(),
            mockPriceService,
            const FeeConfig(),
            mockMarketplaceConfig,
            mockMarketAccounts,
            mockCurationAttribution,
          ),
          act: (bloc) async {
            bloc.add(
              const MarketEvent.acceptOffer(
                mintAccount: testMintAccount,
                buyer: buyer,
                amount: acceptAmount,
              ),
            );
            await Future<void>.delayed(const Duration(milliseconds: 50));
            bloc.add(const MarketEvent.simulate());
            await Future<void>.delayed(const Duration(milliseconds: 50));
          },
          verify: (bloc) {
            final state =
                bloc.state as TxFlowReady<MarketPrepData, MarketSuccessData>;
            expect(state.data.hasSetupTx, isTrue);
            expect(state.data.isSimulating, isFalse);
            final proceeds = state.data.settleProceeds!;
            expect(proceeds.isResolved, isTrue);
            expect(proceeds.marketFeeRaw, 50000000);
            expect(proceeds.sellerEarningsRaw, 950000000);
            // Not one round-trip was spent simulating a table-creation tx.
            verifyNever(
              mockRpcService.simulateEncodedTransaction(
                any,
                inspectAccounts: anyNamed('inspectAccounts'),
              ),
            );
          },
        );
      });

      group('seller-funded creator rent disclosure', () {
        for (final action in ['accept-offer', 'settle-auction']) {
          for (final royaltyCase in [
            'sole seller',
            'zero royalty',
            'zero share',
          ]) {
            blocTest<MarketBloc, MarketState>(
              '$action protocol fee does not imply other creator rent ($royaltyCase)',
              setUp: () {
                final asset = DigitalAsset(
                  id: testMintAccount,
                  tokenStandard: TokenStandard.cnftV2,
                  isMutable: true,
                  frozen: false,
                  supply: 0,
                  freezeDelegateFrozen: false,
                  permanentFreezeDelegateFrozen: false,
                  hasMasterEditionPlugin: false,
                  owner: testWalletAddress,
                  compressionFlags: 0,
                  primarySaleHappened: true,
                  sellerFeeBasisPoints: royaltyCase == 'zero royalty'
                      ? 0
                      : 1000,
                  tokenMetadataCreators: [
                    OnChainCreator(
                      address: royaltyCase == 'zero royalty'
                          ? 'OTHER_CREATOR'
                          : testWalletAddress,
                      share: 100,
                      verified: true,
                    ),
                    if (royaltyCase == 'zero share')
                      const OnChainCreator(
                        address: 'OTHER_CREATOR',
                        share: 0,
                        verified: true,
                      ),
                  ],
                );
                when(
                  mockDasApi.getAsset(
                    testMintAccount,
                    forceRefresh: anyNamed('forceRefresh'),
                  ),
                ).thenAnswer((_) async => asset);
                when(mockApiV2.acceptOfferTx(any)).thenAnswer(
                  (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
                    result: UnsignedTxWithSetupResponse(
                      tx: testTransactionBase64,
                    ),
                  ),
                );
                when(mockApiV2.settleAuctionTx(any)).thenAnswer(
                  (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
                    result: UnsignedTxWithSetupResponse(
                      tx: testTransactionBase64,
                    ),
                  ),
                );
                when(
                  mockRpcService.getAccountLamportsForAddresses(any),
                ).thenAnswer((_) async => const {});
                when(
                  mockRpcService.simulateEncodedTransaction(
                    any,
                    inspectAccounts: anyNamed('inspectAccounts'),
                  ),
                ).thenAnswer(
                  (_) async => const SimulationResult(
                    success: true,
                    inspectedAccountLamports: {
                      testWalletAddress: 9_739_000,
                      kMallowFeeAddress: 250_000,
                    },
                  ),
                );
              },
              build: buildBloc,
              act: (bloc) async {
                final ready = bloc.stream.firstWhere(
                  (s) => s is TxFlowReady<MarketPrepData, MarketSuccessData>,
                );
                const amount = MarketPrice(rawAmount: 10_000_000);
                bloc.add(
                  action == 'accept-offer'
                      ? const MarketEvent.acceptOffer(
                          mintAccount: testMintAccount,
                          buyer: buyer,
                          amount: amount,
                        )
                      : const MarketEvent.settleAuction(
                          mintAccount: testMintAccount,
                          winningBid: amount,
                        ),
                );
                await ready;
                final resolved = bloc.stream.firstWhere(
                  (s) =>
                      s is TxFlowReady<MarketPrepData, MarketSuccessData> &&
                      !s.data.isSimulating &&
                      s.data.settleProceeds?.isResolved == true,
                );
                bloc.add(const MarketEvent.simulate());
                await resolved;
              },
              verify: (bloc) {
                final state =
                    bloc.state
                        as TxFlowReady<MarketPrepData, MarketSuccessData>;
                expect(
                  state.data.settleProceedsFallback!.royaltiesToOthersRaw,
                  0,
                );
                final proceeds = state.data.settleProceeds!;
                expect(proceeds.sellerEarningsRaw, 9_744_000);
                expect(proceeds.marketFeeRaw, 250_000);
                // Synthetic 6,000-lamport protocol cost, separate from the 5,000 tx fee.
                expect(proceeds.royaltiesToOthersRaw, 6_000);
                expect(proceeds.isEstimate, isFalse);
                expect(proceeds.creatorRentMayApply, isFalse);
                verify(
                  mockDasApi.getAsset(
                    testMintAccount,
                    forceRefresh: anyNamed('forceRefresh'),
                  ),
                ).called(1);
              },
            );
          }
        }

        const royaltyAsset = DigitalAsset(
          id: testMintAccount,
          tokenStandard: TokenStandard.nft,
          isMutable: true,
          frozen: false,
          supply: 0,
          freezeDelegateFrozen: false,
          permanentFreezeDelegateFrozen: false,
          hasMasterEditionPlugin: false,
          owner: testWalletAddress,
          primarySaleHappened: true,
          sellerFeeBasisPoints: 1000,
          tokenMetadataCreators: [
            OnChainCreator(address: 'CREATOR_A', share: 50, verified: true),
            OnChainCreator(address: 'CREATOR_B', share: 50, verified: true),
          ],
        );

        for (final mint in <String?>[null, solMint, usdcMint]) {
          for (final simulateSuccess in [false, true]) {
            blocTest<MarketBloc, MarketState>(
              'qualifies only native fallback and clears the estimate after '
              'a measured payout ($mint, success=$simulateSuccess)',
              setUp: () {
                when(
                  mockDasApi.getAsset(
                    testMintAccount,
                    forceRefresh: anyNamed('forceRefresh'),
                  ),
                ).thenAnswer((_) async => royaltyAsset);
                when(mockApiV2.acceptOfferTx(any)).thenAnswer(
                  (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
                    result: UnsignedTxWithSetupResponse(
                      tx: testTransactionBase64,
                    ),
                  ),
                );
                when(
                  mockRpcService.resolveAssociatedTokenAccount(
                    owner: anyNamed('owner'),
                    mint: anyNamed('mint'),
                  ),
                ).thenAnswer(
                  (call) async => call.namedArguments[#owner] as String,
                );
                when(
                  mockRpcService.getAccountLamportsForAddresses(any),
                ).thenAnswer((_) async => const {});
                when(
                  mockRpcService.getTokenAccountAmount(any),
                ).thenAnswer((_) async => 0);
                when(
                  mockRpcService.simulateEncodedTransaction(
                    any,
                    inspectAccounts: anyNamed('inspectAccounts'),
                  ),
                ).thenAnswer(
                  (_) async => SimulationResult(
                    success: simulateSuccess,
                    inspectedAccountLamports: const {
                      testWalletAddress: 7_963_240,
                      kMallowFeeAddress: 250_000,
                    },
                    inspectedAccountTokenAmounts: const {
                      testWalletAddress: 8_750_000,
                      kMallowFeeAddress: 250_000,
                    },
                  ),
                );
              },
              build: buildBloc,
              act: (bloc) async {
                final ready = bloc.stream.firstWhere(
                  (s) => s is TxFlowReady<MarketPrepData, MarketSuccessData>,
                );
                bloc.add(
                  MarketEvent.acceptOffer(
                    mintAccount: testMintAccount,
                    buyer: buyer,
                    amount: MarketPrice(
                      rawAmount: 10_000_000,
                      currencyMint: mint,
                    ),
                  ),
                );
                await ready;
                final resolved = bloc.stream.firstWhere(
                  (s) =>
                      s is TxFlowReady<MarketPrepData, MarketSuccessData> &&
                      !s.data.isSimulating &&
                      s.data.settleProceeds?.isResolved == true,
                );
                bloc.add(const MarketEvent.simulate());
                await resolved;
              },
              verify: (bloc) {
                final state =
                    bloc.state
                        as TxFlowReady<MarketPrepData, MarketSuccessData>;
                final native = mint == null || mint == solMint;
                final fallback = state.data.settleProceedsFallback!;
                final proceeds = state.data.settleProceeds!;
                expect(fallback.sellerEarningsRaw, 8_750_000);
                expect(fallback.royaltiesToOthersRaw, 1_000_000);
                expect(fallback.isEstimate, native);
                expect(proceeds.isEstimate, native && !simulateSuccess);
                expect(proceeds.creatorRentMayApply, native);
                expect(proceeds.marketFeeRaw, 250_000);
                expect(
                  proceeds.sellerEarningsRaw,
                  native && simulateSuccess ? 7_968_240 : 8_750_000,
                );
                expect(
                  proceeds.royaltiesToOthersRaw,
                  native && simulateSuccess ? 1_781_760 : 1_000_000,
                );
                verify(
                  mockDasApi.getAsset(
                    testMintAccount,
                    forceRefresh: anyNamed('forceRefresh'),
                  ),
                ).called(1);
              },
            );
          }
        }
      });

      // The one exception to that revert: a remote kill. Reverting would drop
      // it silently — no state change for the host to present from — and hand
      // back a Confirm the signing backstop will refuse anyway. The kill must reach
      // the host as a failure so the operator's copy gets shown.
      blocTest<MarketBloc, MarketState>(
        'a toggle re-prepare killed by the switch emits TxFlowFailure instead '
        'of reverting to ready, so the kill is not swallowed',
        setUp: () {
          var calls = 0;
          when(mockApiV2.acceptOfferTx(any)).thenAnswer((_) async {
            calls++;
            if (calls == 1) {
              return ApiResponse<UnsignedTxWithSetupResponse>(
                result: UnsignedTxWithSetupResponse(tx: testTransactionBase64),
              );
            }
            throw const TransactionFlowDisabledException(
              'Accepting offers is paused. Your offer is safe.',
            );
          });
          when(
            mockRpcService.resolveAssociatedTokenAccount(
              owner: anyNamed('owner'),
              mint: anyNamed('mint'),
            ),
          ).thenThrow(Exception('no ata'));
          when(
            mockDasApi.getAsset(
              testMintAccount,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer((_) async => eligibleAsset);
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) async {
          bloc.add(
            const MarketEvent.acceptOffer(
              mintAccount: testMintAccount,
              buyer: buyer,
              amount: acceptAmountUsdc,
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 50));
          bloc.add(
            const MarketEvent.setAcceptOfferSplit(disablePrimarySplit: false),
          );
          await Future<void>.delayed(const Duration(milliseconds: 50));
        },
        expect: () => [
          isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>(),
          isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
          isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>()
              .having(
                (s) => s.failure.isFlowDisabled,
                'failure.isFlowDisabled',
                isTrue,
              )
              // Verbatim — never "Failed to prepare accept offer: …".
              .having(
                (s) => s.failure.message,
                'failure.message',
                'Accepting offers is paused. Your offer is safe.',
              ),
        ],
      );

      // The "Direct all proceeds to creators" gate (showDirectProceedsOption)
      // mirrors webapp `isSecondaryMarket` + `showDirectProceedsOption`, NOT
      // the old `updateAuthority == seller` predicate. testWalletAddress is the
      // connected seller; a creator address distinct from it makes the split a
      // real (non-no-op) redirect.
      const otherCreator = 'CreAtoR11111111111111111111111111111111111';
      const collectionMint = 'CoLLecT10n11111111111111111111111111111111';

      DigitalAsset gateAsset({
        required TokenStandard standard,
        bool primarySaleHappened = false,
        // Defaults to the connected seller — anything else is refused by the
        // eligibility gate before the proceeds gate is ever consulted.
        String owner = testWalletAddress,
        String? updateAuthority,
        String? collectionKey,
        int? royaltiesPluginBasisPoints,
        List<OnChainCreator> royaltiesPluginCreators = const [],
        List<OnChainCreator> tokenMetadataCreators = const [],
        List<String> verifiedCreators = const [],
      }) => DigitalAsset(
        verifiedCreators: verifiedCreators,
        id: testMintAccount,
        tokenStandard: standard,
        isMutable: true,
        frozen: false,
        supply: 0,
        freezeDelegateFrozen: false,
        permanentFreezeDelegateFrozen: false,
        hasMasterEditionPlugin: false,
        owner: owner,
        updateAuthority: updateAuthority,
        collectionKey: collectionKey,
        primarySaleHappened: primarySaleHappened,
        royaltiesPluginBasisPoints: royaltiesPluginBasisPoints,
        royaltiesPluginCreators: royaltiesPluginCreators,
        tokenMetadataCreators: tokenMetadataCreators,
      );

      MarketBloc buildGateBloc() => MarketBloc(
        mockApi,
        mockApiV2,
        mockWalletManager,
        mockRpcService,
        mockAuthService,
        mockDasApi,
        makeFlow(),
        mockPriceService,
        const FeeConfig(),
        mockMarketplaceConfig,
        mockMarketAccounts,
        mockCurationAttribution,
      );

      // False-negative of the OLD predicate: a genuine primary sale
      // (primarySaleHappened == false) whose first creator isn't the seller
      // must SHOW the toggle even though the seller is NOT the update
      // authority. The removed `updateAuthority == seller` gate wrongly hid it.
      blocTest<MarketBloc, MarketState>(
        'shows the toggle on an unsold TM NFT even when the seller is not the '
        'update authority',
        setUp: () {
          when(mockApiV2.acceptOfferTx(any)).thenAnswer(
            (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
              result: UnsignedTxWithSetupResponse(tx: testTransactionBase64),
            ),
          );
          when(
            mockDasApi.getAsset(
              testMintAccount,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer(
            (_) async => gateAsset(
              standard: TokenStandard.nft,
              // Someone other than the seller holds the update authority.
              updateAuthority: otherCreator,
              tokenMetadataCreators: const [
                OnChainCreator(
                  address: otherCreator,
                  share: 100,
                  verified: true,
                ),
              ],
            ),
          );
        },
        build: buildGateBloc,
        act: (bloc) => bloc.add(
          const MarketEvent.acceptOffer(
            mintAccount: testMintAccount,
            buyer: buyer,
            amount: acceptAmount,
          ),
        ),
        expect: () => [
          isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>().having(
            (s) => s.data.showDirectProceedsOption,
            'showDirectProceedsOption',
            true,
          ),
        ],
        verify: (_) {
          // Token-metadata standards never fetch the collection.
          verifyNever(
            mockDasApi.getAsset(
              collectionMint,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          );
        },
      );

      // False-positive of the OLD predicate: once primarySaleHappened flips
      // true the asset trades secondary and the toggle must HIDE — even when
      // the seller IS the update authority (which the old gate keyed on).
      blocTest<MarketBloc, MarketState>(
        'hides the toggle once a TM NFT has had its primary sale, even when '
        'the seller is the update authority',
        setUp: () {
          when(mockApiV2.acceptOfferTx(any)).thenAnswer(
            (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
              result: UnsignedTxWithSetupResponse(tx: testTransactionBase64),
            ),
          );
          when(
            mockDasApi.getAsset(
              testMintAccount,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer(
            (_) async => gateAsset(
              standard: TokenStandard.nft,
              primarySaleHappened: true,
              updateAuthority: testWalletAddress,
              tokenMetadataCreators: const [
                OnChainCreator(
                  address: otherCreator,
                  share: 100,
                  verified: true,
                ),
              ],
            ),
          );
        },
        build: buildGateBloc,
        act: (bloc) => bloc.add(
          const MarketEvent.acceptOffer(
            mintAccount: testMintAccount,
            buyer: buyer,
            amount: acceptAmount,
          ),
        ),
        expect: () => [
          isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>().having(
            (s) => s.data.showDirectProceedsOption,
            'showDirectProceedsOption',
            false,
          ),
        ],
      );

      // A Core asset carrying no royalties plugin of its own reads
      // creators from its parent collection's plugin (Helius doesn't merge
      // them), so the gate must fetch the collection to see the non-seller
      // creator and show the toggle. owner == collection.updateAuthority keeps
      // it a primary sale.
      blocTest<MarketBloc, MarketState>(
        'shows the toggle for a Core asset whose royalties live on its parent '
        'collection (second getAsset)',
        setUp: () {
          when(mockApiV2.acceptOfferTx(any)).thenAnswer(
            (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
              result: UnsignedTxWithSetupResponse(tx: testTransactionBase64),
            ),
          );
          when(
            mockDasApi.getAsset(
              testMintAccount,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer(
            (_) async => gateAsset(
              standard: TokenStandard.core,
              collectionKey: collectionMint,
              // No own royalties plugin.
            ),
          );
          when(
            mockDasApi.getAsset(
              collectionMint,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer(
            (_) async => gateAsset(
              standard: TokenStandard.coreCollection,
              // owner == collection updateAuthority, which signed ⇒ primary
              // sale. The seller must also be the holder or the eligibility gate
              // refuses first, so both are the connected wallet.
              updateAuthority: testWalletAddress,
              verifiedCreators: const [testWalletAddress],
              royaltiesPluginBasisPoints: 500,
              royaltiesPluginCreators: const [
                OnChainCreator(
                  address: otherCreator,
                  share: 100,
                  verified: true,
                ),
              ],
            ),
          );
        },
        build: buildGateBloc,
        act: (bloc) => bloc.add(
          const MarketEvent.acceptOffer(
            mintAccount: testMintAccount,
            buyer: buyer,
            amount: acceptAmount,
          ),
        ),
        expect: () => [
          isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>().having(
            (s) => s.data.showDirectProceedsOption,
            'showDirectProceedsOption',
            true,
          ),
        ],
        verify: (_) {
          verify(
            mockDasApi.getAsset(
              collectionMint,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).called(1);
        },
      );

      // Without its collection a grouped Core sale cannot be classified, so
      // after a second read the gate hides the toggle and estimates nothing.
      // It never crashes the prepare.
      blocTest<MarketBloc, MarketState>(
        'hides the toggle without crashing when the Core collection fetch '
        'throws',
        setUp: () {
          when(mockApiV2.acceptOfferTx(any)).thenAnswer(
            (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
              result: UnsignedTxWithSetupResponse(tx: testTransactionBase64),
            ),
          );
          when(
            mockDasApi.getAsset(
              testMintAccount,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer(
            (_) async => gateAsset(
              standard: TokenStandard.core,
              collectionKey: collectionMint,
            ),
          );
          when(
            mockDasApi.getAsset(
              collectionMint,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenThrow(Exception('collection lookup failed'));
        },
        build: buildGateBloc,
        act: (bloc) => bloc.add(
          const MarketEvent.acceptOffer(
            mintAccount: testMintAccount,
            buyer: buyer,
            amount: acceptAmount,
          ),
        ),
        expect: () => [
          isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>().having(
            (s) => s.data.showDirectProceedsOption,
            'showDirectProceedsOption',
            false,
          ),
        ],
      );
    });

    group('Settle auction event', () {
      /// Holds the pre-flight's DAS read open so the state *during* it is
      /// assertable.
      late Completer<DigitalAsset> gate;

      const winningBid = MarketPrice(
        rawAmount: 1000000000,
        currencyMint: solMint,
      );

      /// The settled asset as the proceeds pre-flight's DAS read sees it.
      const settledAsset = DigitalAsset(
        id: testMintAccount,
        tokenStandard: TokenStandard.nft,
        isMutable: true,
        frozen: false,
        supply: 0,
        freezeDelegateFrozen: false,
        permanentFreezeDelegateFrozen: false,
        hasMasterEditionPlugin: false,
        owner: testWalletAddress,
      );

      // The artwork screen opens the confirm sheet the instant Settle is
      // tapped, and the sheet picks its layout off the flow state: anything
      // that isn't preparing/ready renders the gas-only "Network fee" row.
      // The proceeds pre-flight costs a DAS read (~a second on a cold RPC), so
      // a bloc that only reaches preparing *after* it flashes a fee line where
      // the seller's shimmering "You'll receive" belongs.
      blocTest<MarketBloc, MarketState>(
        'emits preparing before the proceeds pre-flight so the sheet never '
        'flashes the gas-only fee row',
        setUp: () {
          gate = Completer<DigitalAsset>();
          when(mockApiV2.settleAuctionTx(any)).thenAnswer(
            (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
              result: UnsignedTxWithSetupResponse(tx: testTransactionBase64),
            ),
          );
          when(
            mockDasApi.getAsset(
              testMintAccount,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer((_) => gate.future);
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) async {
          bloc.add(
            const MarketEvent.settleAuction(
              mintAccount: testMintAccount,
              winningBid: winningBid,
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 20));
          expect(
            bloc.state,
            isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
            reason:
                'the confirm sheet is already open while the DAS read is in '
                'flight',
          );
          gate.complete(settledAsset);
          await Future<void>.delayed(const Duration(milliseconds: 50));
        },
        expect: () => [
          isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>().having(
            (s) => s.data.settleProceeds?.grossBidRaw,
            'gross winning bid',
            1000000000,
          ),
        ],
      );

      // Settling a compressed NFT's auction can be compiled against an address
      // lookup table the chain does not have yet; `setupTx` creates it. The
      // executor signs/sends/CONFIRMS each tx before starting the next, so the
      // setup leading the batch is the confirmation barrier. Broadcast in the
      // other order, the settle names a table that does not exist and fails
      // on-chain — leaving the winner unpaid and the asset unmoved.
      blocTest<MarketBloc, MarketState>(
        'a settle WITH setupTx puts it FIRST in the batch so the lookup table '
        'exists before the settle is broadcast',
        setUp: () {
          when(mockApiV2.settleAuctionTx(any)).thenAnswer(
            (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
              result: UnsignedTxWithSetupResponse(
                tx: testTransactionBase64,
                setupTx: setupTransactionBase64,
              ),
            ),
          );
          when(
            mockDasApi.getAsset(
              testMintAccount,
              forceRefresh: anyNamed('forceRefresh'),
            ),
          ).thenAnswer((_) async => settledAsset);
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) => bloc.add(
          const MarketEvent.settleAuction(
            mintAccount: testMintAccount,
            winningBid: winningBid,
          ),
        ),
        expect: () => [
          isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
              .having((s) => s.data.transactionsBase64, 'transactionsBase64', [
                setupTransactionBase64,
                testTransactionBase64,
              ])
              // Keeps the sheet's simulate off the leading table-creation tx,
              // whose lamport delta is rent rather than the seller's payout.
              .having((s) => s.data.hasSetupTx, 'hasSetupTx', isTrue),
        ],
      );
    });

    // Delisting after the leaf's proof has drifted since it was listed, and
    // cancelling a compressed NFT's auction, can each need an address lookup
    // table the chain does not have yet. Same barrier as every other route:
    // the executor confirms each tx before starting the next, so the setup has
    // to lead — the cancel is compiled against the table it creates and fails
    // on-chain if broadcast first.
    group('Cancel listing event', () {
      blocTest<MarketBloc, MarketState>(
        'a delist WITH setupTx puts it FIRST in the batch so the lookup table '
        'exists before the delist is broadcast',
        setUp: () {
          when(mockApiV2.cancelFixedPriceTx(any)).thenAnswer(
            (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
              result: UnsignedTxWithSetupResponse(
                tx: testTransactionBase64,
                setupTx: setupTransactionBase64,
              ),
            ),
          );
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) => bloc.add(
          const MarketEvent.cancelListing(mintAccount: testMintAccount),
        ),
        expect: () => [
          const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
              .having((s) => s.data.actionType, 'actionType', 'cancel-listing')
              .having((s) => s.data.transactionsBase64, 'transactionsBase64', [
                setupTransactionBase64,
                testTransactionBase64,
              ])
              .having((s) => s.data.hasSetupTx, 'hasSetupTx', isTrue),
        ],
      );

      blocTest<MarketBloc, MarketState>(
        'a delist with no setupTx keeps the batch a single tx — no extra '
        'prompt, no rent, for the listings that need no table',
        setUp: () {
          when(mockApiV2.cancelFixedPriceTx(any)).thenAnswer(
            (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
              result: UnsignedTxWithSetupResponse(tx: testTransactionBase64),
            ),
          );
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) => bloc.add(
          const MarketEvent.cancelListing(mintAccount: testMintAccount),
        ),
        expect: () => [
          const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
              .having((s) => s.data.transactionsBase64, 'transactionsBase64', [
                testTransactionBase64,
              ])
              .having((s) => s.data.hasSetupTx, 'hasSetupTx', isFalse),
        ],
      );
    });

    group('Cancel Collector Crypt listing event', () {
      blocTest<MarketBloc, MarketState>(
        'builds the marketplace\'s own cancel for the signer and the card, '
        'under the cancel-listing flow',
        setUp: () {
          when(mockApiV2.delistCollectorCryptTx(any)).thenAnswer(
            (_) async => ApiResponse<UnsignedTxResponse>(
              result: UnsignedTxResponse(tx: testTransactionBase64),
            ),
          );
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) => bloc.add(
          const MarketEvent.cancelCollectorCryptListing(
            mintAccount: testMintAccount,
          ),
        ),
        expect: () => [
          const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
              .having((s) => s.data.actionType, 'actionType', 'cancel-listing')
              .having((s) => s.data.transactionsBase64, 'transactionsBase64', [
                testTransactionBase64,
              ])
              .having((s) => s.data.hasSetupTx, 'hasSetupTx', isFalse),
        ],
        verify: (_) {
          final request =
              verify(
                    mockApiV2.delistCollectorCryptTx(captureAny),
                  ).captured.single
                  as CollectorCryptDelistTxRequest;
          expect(request.asset, testMintAccount);
          expect(request.seller, isNotEmpty);
          // The Mallow listing builder is never asked about this listing.
          verifyNever(mockApiV2.cancelFixedPriceTx(any));
        },
      );
    });

    group('Cancel Tensor listing event', () {
      blocTest<MarketBloc, MarketState>(
        'builds Tensor\'s own cancel for the signer and the asset, with the '
        'priority fee, under the cancel-listing flow',
        setUp: () {
          when(mockApiV2.delistTensorTx(any)).thenAnswer(
            (_) async => ApiResponse<UnsignedTxResponse>(
              result: UnsignedTxResponse(tx: testTransactionBase64),
            ),
          );
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) => bloc.add(
          const MarketEvent.cancelTensorListing(mintAccount: testMintAccount),
        ),
        expect: () => [
          const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
              .having((s) => s.data.actionType, 'actionType', 'cancel-listing')
              .having((s) => s.data.transactionsBase64, 'transactionsBase64', [
                testTransactionBase64,
              ])
              .having((s) => s.data.hasSetupTx, 'hasSetupTx', isFalse),
        ],
        verify: (_) {
          final request =
              verify(mockApiV2.delistTensorTx(captureAny)).captured.single
                  as TensorDelistTxRequest;
          expect(request.asset, testMintAccount);
          expect(request.seller, isNotEmpty);
          expect(
            request.targetPriorityFeeLamports,
            const FeeConfig().priorityFeeLamports,
          );
          // The Mallow listing builder is never asked about this listing.
          verifyNever(mockApiV2.cancelFixedPriceTx(any));
        },
      );
    });

    group('Cancel auction event', () {
      blocTest<MarketBloc, MarketState>(
        'a cancel WITH setupTx puts it FIRST in the batch so the lookup table '
        'exists before the cancel is broadcast',
        setUp: () {
          when(mockApiV2.cancelAuctionTx(any)).thenAnswer(
            (_) async => ApiResponse<UnsignedTxWithSetupResponse>(
              result: UnsignedTxWithSetupResponse(
                tx: testTransactionBase64,
                setupTx: setupTransactionBase64,
              ),
            ),
          );
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) => bloc.add(
          const MarketEvent.cancelAuction(mintAccount: testMintAccount),
        ),
        expect: () => [
          const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
              .having((s) => s.data.actionType, 'actionType', 'cancel-auction')
              .having((s) => s.data.transactionsBase64, 'transactionsBase64', [
                setupTransactionBase64,
                testTransactionBase64,
              ])
              .having((s) => s.data.hasSetupTx, 'hasSetupTx', isTrue),
        ],
      );
    });

    group('Simulate event', () {
      blocTest<MarketBloc, MarketState>(
        'simulates transaction successfully',
        setUp: () {
          when(
            mockRpcService.simulateWithDelta(
              address: anyNamed('address'),
              simulate: anyNamed('simulate'),
            ),
          ).thenAnswer(
            (_) async => const SimulationDelta(
              result: SimulationResult(success: true, unitsConsumed: 50000),
            ),
          );
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        seed: () => TxFlowReady<MarketPrepData, MarketSuccessData>(
          MarketPrepData(
            transactionsBase64: [testTransactionBase64],
            mintAccount: testMintAccount,
            actionType: 'buy',
            flow: AppFlow.fixedPriceBuy,
            totalCost: const MarketPrice(rawAmount: 1e9),
            estimatedFeeLamports: 5000,
          ),
        ),
        act: (bloc) => bloc.add(const MarketEvent.simulate()),
        expect: () => [
          TxFlowReady<MarketPrepData, MarketSuccessData>(
            MarketPrepData(
              transactionsBase64: [testTransactionBase64],
              mintAccount: testMintAccount,
              actionType: 'buy',
              flow: AppFlow.fixedPriceBuy,
              totalCost: const MarketPrice(rawAmount: 1e9),
              estimatedFeeLamports: 5000,
              isSimulating: true,
            ),
          ),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
              .having((s) => s.data.isSimulating, 'isSimulating', false)
              .having(
                (s) => s.data.simulationResult?.success,
                'simulation success',
                true,
              ),
        ],
      );

      blocTest<MarketBloc, MarketState>(
        'handles simulation failure',
        setUp: () {
          when(
            mockRpcService.simulateWithDelta(
              address: anyNamed('address'),
              simulate: anyNamed('simulate'),
            ),
          ).thenAnswer(
            (_) async => const SimulationDelta(
              result: SimulationResult(
                success: false,
                error: 'Insufficient funds',
              ),
            ),
          );
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        seed: () => TxFlowReady<MarketPrepData, MarketSuccessData>(
          MarketPrepData(
            transactionsBase64: [testTransactionBase64],
            mintAccount: testMintAccount,
            actionType: 'buy',
            flow: AppFlow.fixedPriceBuy,
            totalCost: const MarketPrice(rawAmount: 1e9),
            estimatedFeeLamports: 5000,
          ),
        ),
        act: (bloc) => bloc.add(const MarketEvent.simulate()),
        expect: () => [
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>().having(
            (s) => s.data.isSimulating,
            'isSimulating',
            true,
          ),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
              .having((s) => s.data.isSimulating, 'isSimulating', false)
              .having(
                (s) => s.data.simulationResult?.success,
                'simulation success',
                false,
              )
              .having(
                (s) => s.data.simulationResult?.error,
                'error message',
                'Insufficient funds',
              ),
        ],
      );

      blocTest<MarketBloc, MarketState>(
        'does nothing when not in readyToSign state',
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        seed: () => const TxFlowIdle<MarketPrepData, MarketSuccessData>(),
        act: (bloc) => bloc.add(const MarketEvent.simulate()),
        expect: () => <MarketState>[],
      );

      // The burn flow specifically fetches the payer's pre-balance and
      // asks the RPC to return post-simulation lamports so the
      // confirmation sheet can render "You'll receive ~X SOL". Diff =
      // post − pre (already net of fee). These tests guard the wiring
      // because the breakdown only renders this row when the bloc
      // publishes the delta.
      blocTest<MarketBloc, MarketState>(
        'simulates burn and threads payer lamport delta into state',
        setUp: () {
          // Burn nets a rent refund (~0.002 SOL) minus the tx fee — a
          // positive post−pre delta the service computes and the bloc threads
          // straight into state.
          when(
            mockRpcService.simulateWithDelta(
              address: anyNamed('address'),
              simulate: anyNamed('simulate'),
            ),
          ).thenAnswer(
            (_) async => const SimulationDelta(
              result: SimulationResult(success: true, unitsConsumed: 5000),
              lamportsDelta: 1_995_000,
            ),
          );
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        seed: () => TxFlowReady<MarketPrepData, MarketSuccessData>(
          MarketPrepData(
            transactionsBase64: [testTransactionBase64],
            mintAccount: testMintAccount,
            actionType: 'burn',
            flow: AppFlow.nftBurn,
            totalCost: const MarketPrice(rawAmount: 0),
            estimatedFeeLamports: 5000,
          ),
        ),
        act: (bloc) => bloc.add(const MarketEvent.simulate()),
        expect: () => [
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>().having(
            (s) => s.data.isSimulating,
            'isSimulating',
            true,
          ),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
              .having((s) => s.data.isSimulating, 'isSimulating', false)
              .having(
                (s) => s.data.simulatedPayerLamportsDelta,
                'payer delta',
                1_995_000,
              ),
        ],
        verify: (_) {
          // The burn payer must be passed so the service inspects it and the
          // breakdown can render the refund row.
          final captured =
              verify(
                    mockRpcService.simulateWithDelta(
                      address: captureAnyNamed('address'),
                      simulate: anyNamed('simulate'),
                    ),
                  ).captured.single
                  as String?;
          expect(captured, testWalletAddress);
        },
      );

      blocTest<MarketBloc, MarketState>(
        'threads a null payer delta while still surfacing the sim result',
        setUp: () {
          // Service couldn't derive a delta (e.g. pre-balance fetch failed)
          // but the simulation itself succeeded — the bloc must still publish
          // the result, just without a refund row.
          when(
            mockRpcService.simulateWithDelta(
              address: anyNamed('address'),
              simulate: anyNamed('simulate'),
            ),
          ).thenAnswer(
            (_) async => const SimulationDelta(
              result: SimulationResult(success: true, unitsConsumed: 1),
            ),
          );
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        seed: () => TxFlowReady<MarketPrepData, MarketSuccessData>(
          MarketPrepData(
            transactionsBase64: [testTransactionBase64],
            mintAccount: testMintAccount,
            actionType: 'burn',
            flow: AppFlow.nftBurn,
            totalCost: const MarketPrice(rawAmount: 0),
            estimatedFeeLamports: 5000,
          ),
        ),
        act: (bloc) => bloc.add(const MarketEvent.simulate()),
        expect: () => [
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>().having(
            (s) => s.data.isSimulating,
            'isSimulating',
            true,
          ),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
              .having((s) => s.data.isSimulating, 'isSimulating', false)
              .having(
                (s) => s.data.simulatedPayerLamportsDelta,
                'payer delta',
                isNull,
              )
              .having(
                (s) => s.data.simulationResult?.success,
                'simulation success',
                true,
              ),
        ],
      );

      blocTest<MarketBloc, MarketState>(
        'passes a null address (no inspection) for non-burn action types',
        setUp: () {
          when(
            mockRpcService.simulateWithDelta(
              address: anyNamed('address'),
              simulate: anyNamed('simulate'),
            ),
          ).thenAnswer(
            (_) async => const SimulationDelta(
              result: SimulationResult(success: true, unitsConsumed: 1),
            ),
          );
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        seed: () => TxFlowReady<MarketPrepData, MarketSuccessData>(
          MarketPrepData(
            transactionsBase64: [testTransactionBase64],
            mintAccount: testMintAccount,
            actionType: 'buy',
            flow: AppFlow.fixedPriceBuy,
            totalCost: const MarketPrice(rawAmount: 1e9),
            estimatedFeeLamports: 5000,
          ),
        ),
        act: (bloc) => bloc.add(const MarketEvent.simulate()),
        expect: () => [
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
              .having((s) => s.data.isSimulating, 'isSimulating', false)
              .having(
                (s) => s.data.simulatedPayerLamportsDelta,
                'payer delta',
                isNull,
              ),
        ],
        verify: (_) {
          // Avoid the extra pre-balance roundtrip on the hot buy/offer path:
          // a null address tells the service to skip inspection entirely.
          final captured =
              verify(
                    mockRpcService.simulateWithDelta(
                      address: captureAnyNamed('address'),
                      simulate: anyNamed('simulate'),
                    ),
                  ).captured.single
                  as String?;
          expect(captured, isNull);
        },
      );
    });

    group('ConfirmAndSign event', () {
      blocTest<MarketBloc, MarketState>(
        'emits signing then error when wallet signing fails',
        setUp: () {
          when(
            mockWalletManager.signCompiledTx(
              unsignedTx: anyNamed('unsignedTx'),
              additionalSigners: anyNamed('additionalSigners'),
            ),
          ).thenThrow(Exception('Mock signing failure'));
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        seed: () => TxFlowReady<MarketPrepData, MarketSuccessData>(
          MarketPrepData(
            transactionsBase64: [testTransactionBase64],
            mintAccount: testMintAccount,
            actionType: 'buy',
            flow: AppFlow.fixedPriceBuy,
            totalCost: const MarketPrice(rawAmount: 1e9),
            estimatedFeeLamports: 5000,
          ),
        ),
        act: (bloc) => bloc.add(const MarketEvent.confirmAndSign()),
        expect: () => [
          const TxFlowSigning<MarketPrepData, MarketSuccessData>(),
          isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>().having(
            (e) => e.failure.message,
            'message',
            contains('Transaction failed'),
          ),
        ],
      );

      blocTest<MarketBloc, MarketState>(
        'transitions through signing to broadcasting then error when broadcast fails',
        setUp: () {
          // Return the same SignedTx the helper passed in — fine for the
          // mock since sendTransaction won't actually inspect it.
          when(
            mockWalletManager.signCompiledTx(
              unsignedTx: anyNamed('unsignedTx'),
              additionalSigners: anyNamed('additionalSigners'),
            ),
          ).thenAnswer(
            (invocation) async =>
                invocation.namedArguments[#unsignedTx] as SignedTx,
          );
          when(
            mockRpcService.sendTransaction(any),
          ).thenThrow(Exception('Mock broadcast failure'));
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        seed: () => TxFlowReady<MarketPrepData, MarketSuccessData>(
          MarketPrepData(
            transactionsBase64: [testTransactionBase64],
            mintAccount: testMintAccount,
            actionType: 'buy',
            flow: AppFlow.fixedPriceBuy,
            totalCost: const MarketPrice(rawAmount: 1e9),
            estimatedFeeLamports: 5000,
          ),
        ),
        act: (bloc) => bloc.add(const MarketEvent.confirmAndSign()),
        expect: () => [
          const TxFlowSigning<MarketPrepData, MarketSuccessData>(),
          const TxFlowBroadcasting<MarketPrepData, MarketSuccessData>(),
          isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>().having(
            (e) => e.failure.message,
            'message',
            contains('Transaction failed'),
          ),
        ],
      );

      blocTest<MarketBloc, MarketState>(
        'does nothing when not in readyToSign state',
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        seed: () => const TxFlowIdle<MarketPrepData, MarketSuccessData>(),
        act: (bloc) => bloc.add(const MarketEvent.confirmAndSign()),
        expect: () => <MarketState>[],
      );

      // Cancellation is a clean abort — the bloc routes it via
      // [AppFailure.cancelled] and surfaces the raw message verbatim
      // instead of prefixing it with "Transaction failed". This matters
      // because the confirmation sheet shows the error string to the user
      // and "Transaction failed: cancelled" would look like a hard failure.
      blocTest<MarketBloc, MarketState>(
        'classifies signing cancellation distinctly from other errors',
        setUp: () {
          when(
            mockWalletManager.signCompiledTx(
              unsignedTx: anyNamed('unsignedTx'),
              additionalSigners: anyNamed('additionalSigners'),
            ),
          ).thenThrow(
            const TransactionAuthCancelledException(
              TransactionAuthOutcome.cancelled,
            ),
          );
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        seed: () => TxFlowReady<MarketPrepData, MarketSuccessData>(
          MarketPrepData(
            transactionsBase64: [testTransactionBase64],
            mintAccount: testMintAccount,
            actionType: 'buy',
            flow: AppFlow.fixedPriceBuy,
            totalCost: const MarketPrice(rawAmount: 1e9),
            estimatedFeeLamports: 5000,
          ),
        ),
        act: (bloc) => bloc.add(const MarketEvent.confirmAndSign()),
        expect: () => [
          const TxFlowSigning<MarketPrepData, MarketSuccessData>(),
          isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>()
              .having(
                (e) => e.failure.message,
                'message',
                'Authentication cancelled.',
              )
              .having(
                (e) => e.failure.message,
                'no "Transaction failed" prefix',
                isNot(contains('Transaction failed')),
              ),
        ],
      );
    });

    group('Reset event', () {
      blocTest<MarketBloc, MarketState>(
        'resets to initial state from readyToSign',
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        seed: () => TxFlowReady<MarketPrepData, MarketSuccessData>(
          MarketPrepData(
            transactionsBase64: [testTransactionBase64],
            mintAccount: testMintAccount,
            actionType: 'buy',
            flow: AppFlow.fixedPriceBuy,
            totalCost: const MarketPrice(rawAmount: 1e9),
            estimatedFeeLamports: 5000,
          ),
        ),
        act: (bloc) => bloc.add(const MarketEvent.reset()),
        expect: () => [const TxFlowIdle<MarketPrepData, MarketSuccessData>()],
      );

      blocTest<MarketBloc, MarketState>(
        'resets to initial state from error',
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        seed: () => const TxFlowFailure<MarketPrepData, MarketSuccessData>(
          AppFailure.unknown('Some error'),
        ),
        act: (bloc) => bloc.add(const MarketEvent.reset()),
        expect: () => [const TxFlowIdle<MarketPrepData, MarketSuccessData>()],
      );

      blocTest<MarketBloc, MarketState>(
        'resets to initial state from a settled success (indexed != null)',
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        seed: () => const TxFlowSuccess<MarketPrepData, MarketSuccessData>(
          signature: testSignature,
          result: MarketSuccessData(
            explorerUrl: 'https://orbmarkets.io/tx/$testSignature',
            actionType: 'buy',
            mintAccount: testMintAccount,
            indexed: true,
          ),
        ),
        act: (bloc) => bloc.add(const MarketEvent.reset()),
        expect: () => [const TxFlowIdle<MarketPrepData, MarketSuccessData>()],
      );

      // The pipeline sheet pops ~800ms after the optimistic (indexed=null)
      // success and resets — but the entry-indexing poll lands seconds later.
      // Resetting then would drop the ack on an idle state and the artwork
      // screen would never see the `indexed` flip that clears its pending-
      // indexer gate (the bid sheet would stay hidden). So a reset from an
      // optimistic success is deferred until the ack arrives.
      blocTest<MarketBloc, MarketState>(
        'defers reset from an optimistic success (indexed == null)',
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        seed: () => const TxFlowSuccess<MarketPrepData, MarketSuccessData>(
          signature: testSignature,
          result: MarketSuccessData(
            explorerUrl: 'https://orbmarkets.io/tx/$testSignature',
            actionType: 'bid',
            mintAccount: testMintAccount,
          ),
        ),
        act: (bloc) => bloc.add(const MarketEvent.reset()),
        // No emission — the success state is held alive for the pending ack.
        expect: () => <MarketState>[],
      );

      // Once the deferred ack lands, the `indexed` flip is emitted first (so
      // listeners run their post-tx refresh) and only then does the held reset
      // tear the flow down to idle.
      blocTest<MarketBloc, MarketState>(
        'applies the deferred reset after the indexedAck flips indexed',
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        seed: () => const TxFlowSuccess<MarketPrepData, MarketSuccessData>(
          signature: testSignature,
          result: MarketSuccessData(
            explorerUrl: 'https://orbmarkets.io/tx/$testSignature',
            actionType: 'bid',
            mintAccount: testMintAccount,
          ),
        ),
        act: (bloc) {
          bloc.add(const MarketEvent.reset());
          bloc.add(
            const MarketEvent.indexedAck(signature: testSignature, ok: true),
          );
        },
        expect: () => const [
          TxFlowSuccess<MarketPrepData, MarketSuccessData>(
            signature: testSignature,
            result: MarketSuccessData(
              explorerUrl: 'https://orbmarkets.io/tx/$testSignature',
              actionType: 'bid',
              mintAccount: testMintAccount,
              indexed: true,
            ),
          ),
          TxFlowIdle<MarketPrepData, MarketSuccessData>(),
        ],
      );

      // The artwork *detail* screen refetches off the `indexed` flip, but the
      // browse/list surfaces that render the same piece — home rails,
      // collection and curation grids, profile grids — are not subscribed to
      // it. Without an app-wide fan-out they keep serving the pre-action
      // price and listing badge (webapp: `invalidateAssetQueries` runs on
      // every money mutation, not just on edits).
      blocTest<MarketBloc, MarketState>(
        'fans the acked mint out to the browse/list surfaces',
        setUp: () {
          final signal = ArtworkEditedSignal();
          if (sl.isRegistered<ArtworkEditedSignal>()) {
            sl.unregister<ArtworkEditedSignal>();
          }
          sl.registerSingleton<ArtworkEditedSignal>(signal);
          editedMints = [];
          editedSub = signal.stream.listen(editedMints.add);
        },
        tearDown: () async {
          await editedSub?.cancel();
          editedSub = null;
          if (sl.isRegistered<ArtworkEditedSignal>()) {
            sl.unregister<ArtworkEditedSignal>();
          }
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        seed: () => const TxFlowSuccess<MarketPrepData, MarketSuccessData>(
          signature: testSignature,
          result: MarketSuccessData(
            explorerUrl: 'https://orbmarkets.io/tx/$testSignature',
            actionType: 'buy',
            mintAccount: testMintAccount,
          ),
        ),
        act: (bloc) => bloc.add(
          const MarketEvent.indexedAck(signature: testSignature, ok: true),
        ),
        wait: const Duration(milliseconds: 10),
        verify: (_) => expect(editedMints, [testMintAccount]),
      );
    });

    // Every consumer of a market action gates its post-tx refetch on the
    // `indexed` flip — the offers inbox refresh (`marketOffersListenWhen` +
    // `_onMarketState`) and the artwork screen's pending-indexer gate clear.
    // `_onIndexedAck` drops an ack whose state moved on, so without a flush a
    // second action started before the first ack lands would strand the first
    // flow on `indexed == null`: the settled offer keeps a live Accept/Cancel
    // pill re-prompting the signer against a closed Offer PDA until a manual
    // pull-to-refresh. The deferred-reset path covers only the reset case.
    group('Pending indexer ack superseded by a second flow', () {
      blocTest<MarketBloc, MarketState>(
        'flushes the unacked success (indexed=false) before the second flow, '
        'and drops the late ack so exactly one flip is observed',
        setUp: () {
          when(mockApiV2.buyFixedPriceTx(any)).thenAnswer(
            (_) async => ApiResponse<BuyFixedPriceTxResponse>(
              result: BuyFixedPriceTxResponse(tx: testTransactionBase64),
            ),
          );
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        // Offer just accepted, chain-confirmed, indexer poll still in flight.
        seed: () => const TxFlowSuccess<MarketPrepData, MarketSuccessData>(
          signature: testSignature,
          result: MarketSuccessData(
            explorerUrl: 'https://orbmarkets.io/tx/$testSignature',
            actionType: 'accept-offer',
            mintAccount: testMintAccount,
          ),
        ),
        act: (bloc) {
          // The pipeline sheet pops and resets — deferred, as before.
          bloc.add(const MarketEvent.reset());
          // …then the user immediately starts another market action.
          bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.oneOfOne,
            ),
          );
          // The first flow's ack finally lands, now on the second flow's
          // state. `_onIndexedAck` drops it — which is why the flush had to
          // happen above.
          bloc.add(
            const MarketEvent.indexedAck(signature: testSignature, ok: true),
          );
        },
        expect: () => [
          // The flush: listeners see the flip and refetch the resolved row.
          const TxFlowSuccess<MarketPrepData, MarketSuccessData>(
            signature: testSignature,
            result: MarketSuccessData(
              explorerUrl: 'https://orbmarkets.io/tx/$testSignature',
              actionType: 'accept-offer',
              mintAccount: testMintAccount,
              indexed: false,
            ),
          ),
          // …then the second flow proceeds normally. No second `TxFlowSuccess`
          // for `testSignature` — the late ack was dropped, so the inbox
          // refresh fires exactly once.
          const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>().having(
            (s) => s.data.actionType,
            'actionType',
            'buy',
          ),
        ],
      );

      blocTest<MarketBloc, MarketState>(
        'does not re-flip an already-acked success when a second flow starts',
        setUp: () {
          when(mockApiV2.buyFixedPriceTx(any)).thenAnswer(
            (_) async => ApiResponse<BuyFixedPriceTxResponse>(
              result: BuyFixedPriceTxResponse(tx: testTransactionBase64),
            ),
          );
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        seed: () => const TxFlowSuccess<MarketPrepData, MarketSuccessData>(
          signature: testSignature,
          result: MarketSuccessData(
            explorerUrl: 'https://orbmarkets.io/tx/$testSignature',
            actionType: 'accept-offer',
            mintAccount: testMintAccount,
          ),
        ),
        act: (bloc) {
          // Normal path: the ack lands first…
          bloc.add(
            const MarketEvent.indexedAck(signature: testSignature, ok: true),
          );
          // …and only then does the next action start.
          bloc.add(
            const MarketEvent.buy(
              mintAccount: testMintAccount,
              supplyType: SupplyType.oneOfOne,
            ),
          );
        },
        expect: () => [
          // One flip, from the real ack — the flush must not add a second
          // (`indexed=false`) emission, which would double the inbox refetch.
          const TxFlowSuccess<MarketPrepData, MarketSuccessData>(
            signature: testSignature,
            result: MarketSuccessData(
              explorerUrl: 'https://orbmarkets.io/tx/$testSignature',
              actionType: 'accept-offer',
              mintAccount: testMintAccount,
              indexed: true,
            ),
          ),
          const TxFlowPreparing<MarketPrepData, MarketSuccessData>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>().having(
            (s) => s.data.actionType,
            'actionType',
            'buy',
          ),
        ],
      );
    });

    // The old `SupplyType routing` group here asserted
    // `SupplyTypeX.usesBuySingleTx` / `usesBuyEditionTxs` per supply type. The
    // buy builder no longer routes on those (they cannot tell a secondary
    // `edition-print` from a printable master), so the group pinned a decision
    // nothing makes any more. The routing decision now lives in
    // `resolvePrintableMasterEdition` and is covered per supply type in
    // `edition_buy_routing_test.dart`, with the bloc-level branch assertions
    // in the "Edition artwork" group above.
  });
  void observeRefundArtworkSignals() {
    final signal = ArtworkEditedSignal();
    sl.registerSingleton<ArtworkEditedSignal>(signal);
    editedMints = [];
    final subscription = signal.stream.listen(editedMints.add);
    addTearDown(() async {
      await subscription.cancel();
      await sl.unregister<ArtworkEditedSignal>();
      signal.dispose();
    });
  }

  blocTest<MarketBloc, MarketState>(
    'release SOL refund builds for the active payer and the original bidder',
    setUp: () => when(mockApiV2.pushSolBidRefundTx(any)).thenAnswer(
      (_) async => ApiResponse<UnsignedTxResponse>(
        result: UnsignedTxResponse(tx: testTransactionBase64),
      ),
    ),
    build: () => MarketBloc(
      mockApi,
      mockApiV2,
      mockWalletManager,
      mockRpcService,
      mockAuthService,
      mockDasApi,
      makeFlow(),
      mockPriceService,
      const FeeConfig(),
      mockMarketplaceConfig,
      mockMarketAccounts,
      mockCurationAttribution,
    ),
    act: (bloc) => bloc.add(
      const MarketEvent.releaseSolBidRefund(
        bidder: 'ORIGINAL_BIDDER',
        amount: MarketPrice(rawAmount: 2000000000),
      ),
    ),
    expect: () => [
      isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
      isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
          .having((s) => s.data.actionType, 'action', 'release-sol-bid-refund')
          .having((s) => s.data.flow, 'flow', AppFlow.auctionRefundWithdraw)
          .having((s) => s.data.mintAccount, 'recipient', 'ORIGINAL_BIDDER')
          .having(
            (s) => s.data.totalCost.rawAmount,
            'recorded refund',
            2000000000,
          ),
    ],
    verify: (_) {
      final request =
          verify(mockApiV2.pushSolBidRefundTx(captureAny)).captured.single
              as PushSolBidRefundTxRequest;
      expect(request.payer, testWalletAddress);
      expect(request.bidder, 'ORIGINAL_BIDDER');
      expect(
        request.targetPriorityFeeLamports,
        const FeeConfig().priorityFeeLamports,
      );
      verifyNever(mockApiV2.withdrawBidRefundTx(any));
      verifyNever(mockApiV2.closeBidRefundClaimTx(any));
    },
  );

  for (final destination in [null, 'ALTERNATIVE']) {
    blocTest<MarketBloc, MarketState>(
      'release token refund builds for the active payer, original bidder and destination $destination',
      setUp: () => when(mockApiV2.pushBidRefundTx(any)).thenAnswer(
        (_) async => ApiResponse<UnsignedTxResponse>(
          result: UnsignedTxResponse(tx: testTransactionBase64),
        ),
      ),
      build: () => MarketBloc(
        mockApi,
        mockApiV2,
        mockWalletManager,
        mockRpcService,
        mockAuthService,
        mockDasApi,
        makeFlow(),
        mockPriceService,
        const FeeConfig(),
        mockMarketplaceConfig,
        mockMarketAccounts,
        mockCurationAttribution,
      ),
      act: (bloc) => bloc.add(
        MarketEvent.releaseBidRefund(
          bidder: 'ORIGINAL_BIDDER',
          destination: destination,
          amount: const MarketPrice(
            rawAmount: 2000000000,
            currencyMint: usdcMint,
          ),
        ),
      ),
      expect: () => [
        isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
        isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
            .having((s) => s.data.actionType, 'action', 'release-bid-refund')
            .having((s) => s.data.flow, 'flow', AppFlow.auctionRefundWithdraw)
            .having((s) => s.data.mintAccount, 'recipient', 'ORIGINAL_BIDDER')
            .having(
              (s) => s.data.totalCost.rawAmount,
              'recorded refund',
              2000000000,
            ),
      ],
      verify: (_) {
        final request =
            verify(mockApiV2.pushBidRefundTx(captureAny)).captured.single
                as PushBidRefundTxRequest;
        expect(request.payer, testWalletAddress);
        expect(request.bidder, 'ORIGINAL_BIDDER');
        expect(request.mint, usdcMint);
        expect(request.destination, destination);
        verifyNever(mockApiV2.pushSolBidRefundTx(any));
        expect(
          request.targetPriorityFeeLamports,
          const FeeConfig().priorityFeeLamports,
        );
        verifyNever(mockApiV2.withdrawBidRefundTx(any));
        verifyNever(mockApiV2.closeBidRefundClaimTx(any));
      },
    );
  }

  blocTest<MarketBloc, MarketState>(
    'release SOL refund surfaces an already-released claim and never signs or closes',
    setUp: () => when(mockApiV2.pushSolBidRefundTx(any)).thenThrow(
      DioException(
        requestOptions: RequestOptions(
          path: '/tx/auctions/push-sol-bid-refund',
        ),
        type: DioExceptionType.badResponse,
        response: Response(
          requestOptions: RequestOptions(
            path: '/tx/auctions/push-sol-bid-refund',
          ),
          statusCode: 400,
          data: {
            'error': {'message': 'No bid refund available'},
          },
        ),
      ),
    ),
    build: () => MarketBloc(
      mockApi,
      mockApiV2,
      mockWalletManager,
      mockRpcService,
      mockAuthService,
      mockDasApi,
      makeFlow(),
      mockPriceService,
      const FeeConfig(),
      mockMarketplaceConfig,
      mockMarketAccounts,
      mockCurationAttribution,
    ),
    act: (bloc) => bloc.add(
      const MarketEvent.releaseSolBidRefund(
        bidder: 'ORIGINAL_BIDDER',
        amount: MarketPrice(rawAmount: 42),
      ),
    ),
    expect: () => [
      isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
      isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>().having(
        (s) => s.failure.message,
        'explanatory error',
        contains('No bid refund available'),
      ),
    ],
    verify: (_) {
      verifyNever(
        mockWalletManager.signCompiledTx(
          unsignedTx: anyNamed('unsignedTx'),
          additionalSigners: anyNamed('additionalSigners'),
        ),
      );
      verifyNever(mockApiV2.closeBidRefundClaimTx(any));
    },
  );

  blocTest<MarketBloc, MarketState>(
    'recover deposit builds the close route as the active rent payer',
    setUp: () => when(mockApiV2.closeBidRefundClaimTx(any)).thenAnswer(
      (_) async => ApiResponse<UnsignedTxResponse>(
        result: UnsignedTxResponse(tx: testTransactionBase64),
      ),
    ),
    build: () => MarketBloc(
      mockApi,
      mockApiV2,
      mockWalletManager,
      mockRpcService,
      mockAuthService,
      mockDasApi,
      makeFlow(),
      mockPriceService,
      const FeeConfig(),
      mockMarketplaceConfig,
      mockMarketAccounts,
      mockCurationAttribution,
    ),
    act: (bloc) =>
        bloc.add(const MarketEvent.recoverBidRefundDeposit(claim: 'CLAIM')),
    expect: () => [
      isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
      isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
          .having(
            (s) => s.data.actionType,
            'action',
            'recover-bid-refund-deposit',
          )
          .having((s) => s.data.flow, 'flow', AppFlow.auctionRefundWithdraw)
          .having((s) => s.data.totalCost.rawAmount, 'outgoing value', 0),
    ],
    verify: (_) {
      final request =
          verify(mockApiV2.closeBidRefundClaimTx(captureAny)).captured.single
              as CloseBidRefundClaimTxRequest;
      expect(request.rentPayer, testWalletAddress);
      expect(request.claim, 'CLAIM');
      expect(
        request.targetPriorityFeeLamports,
        const FeeConfig().priorityFeeLamports,
      );
      verifyNever(mockApiV2.withdrawBidRefundTx(any));
      verifyNever(mockApiV2.bidTx(any));
    },
  );

  blocTest<MarketBloc, MarketState>(
    'recover deposit surfaces stale or nonempty claim refusal without signing',
    setUp: () => when(mockApiV2.closeBidRefundClaimTx(any)).thenThrow(
      DioException(
        requestOptions: RequestOptions(
          path: '/tx/auctions/close-bid-refund-claim',
        ),
        type: DioExceptionType.badResponse,
        response: Response(
          requestOptions: RequestOptions(
            path: '/tx/auctions/close-bid-refund-claim',
          ),
          statusCode: 400,
          data: {
            'message': 'Withdraw the refund balance before closing the claim',
          },
        ),
      ),
    ),
    build: () => MarketBloc(
      mockApi,
      mockApiV2,
      mockWalletManager,
      mockRpcService,
      mockAuthService,
      mockDasApi,
      makeFlow(),
      mockPriceService,
      const FeeConfig(),
      mockMarketplaceConfig,
      mockMarketAccounts,
      mockCurationAttribution,
    ),
    act: (bloc) =>
        bloc.add(const MarketEvent.recoverBidRefundDeposit(claim: 'CLAIM')),
    expect: () => [
      isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
      isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>().having(
        (s) => s.failure.message,
        'reason',
        contains('Withdraw the refund balance'),
      ),
    ],
    verify: (_) => verifyNever(
      mockWalletManager.signCompiledTx(
        unsignedTx: anyNamed('unsignedTx'),
        additionalSigners: anyNamed('additionalSigners'),
      ),
    ),
  );

  blocTest<MarketBloc, MarketState>(
    'recover deposit simulation inspects the rent payer to quote SOL returned',
    setUp: () =>
        when(
          mockRpcService.simulateWithDelta(
            address: anyNamed('address'),
            simulate: anyNamed('simulate'),
          ),
        ).thenAnswer(
          (_) async => const SimulationDelta(
            result: SimulationResult(success: true),
            lamportsDelta: 1234567,
          ),
        ),
    build: () => MarketBloc(
      mockApi,
      mockApiV2,
      mockWalletManager,
      mockRpcService,
      mockAuthService,
      mockDasApi,
      makeFlow(),
      mockPriceService,
      const FeeConfig(),
      mockMarketplaceConfig,
      mockMarketAccounts,
      mockCurationAttribution,
    ),
    seed: () => TxFlowReady<MarketPrepData, MarketSuccessData>(
      MarketPrepData(
        transactionsBase64: [testTransactionBase64],
        mintAccount: 'CLAIM',
        actionType: 'recover-bid-refund-deposit',
        flow: AppFlow.auctionRefundWithdraw,
        totalCost: MarketPrice.zero(),
        estimatedFeeLamports: 5000,
      ),
    ),
    act: (bloc) => bloc.add(const MarketEvent.simulate()),
    expect: () => [
      isA<TxFlowReady<MarketPrepData, MarketSuccessData>>().having(
        (s) => s.data.isSimulating,
        'loading',
        true,
      ),
      isA<TxFlowReady<MarketPrepData, MarketSuccessData>>().having(
        (s) => s.data.simulatedPayerLamportsDelta,
        'SOL returned',
        1234567,
      ),
    ],
    verify: (_) => verify(
      mockRpcService.simulateWithDelta(
        address: testWalletAddress,
        simulate: anyNamed('simulate'),
      ),
    ).called(1),
  );

  blocTest<MarketBloc, MarketState>(
    'SOL refund withdrawal simulates without inspecting the payer balance',
    setUp: () {
      when(
        mockRpcService.simulateEncodedTransaction(
          any,
          inspectAccounts: anyNamed('inspectAccounts'),
        ),
      ).thenAnswer((_) async => const SimulationResult(success: true));
      when(
        mockRpcService.simulateWithDelta(
          address: anyNamed('address'),
          simulate: anyNamed('simulate'),
        ),
      ).thenAnswer((invocation) async {
        final address = invocation.namedArguments[#address] as String?;
        final simulate =
            invocation.namedArguments[#simulate]
                as Future<SimulationResult> Function(List<String>);
        return SimulationDelta(
          result: await simulate(address == null ? const [] : [address]),
        );
      });
    },
    build: () => MarketBloc(
      mockApi,
      mockApiV2,
      mockWalletManager,
      mockRpcService,
      mockAuthService,
      mockDasApi,
      makeFlow(),
      mockPriceService,
      const FeeConfig(),
      mockMarketplaceConfig,
      mockMarketAccounts,
      mockCurationAttribution,
    ),
    seed: () => TxFlowReady<MarketPrepData, MarketSuccessData>(
      MarketPrepData(
        transactionsBase64: [testTransactionBase64],
        mintAccount: solMint,
        actionType: 'withdraw-bid-refund',
        flow: AppFlow.auctionRefundWithdraw,
        totalCost: const MarketPrice(rawAmount: 1000000000),
        estimatedFeeLamports: 5000,
      ),
    ),
    act: (bloc) => bloc.add(const MarketEvent.simulate()),
    expect: () => [
      isA<TxFlowReady<MarketPrepData, MarketSuccessData>>().having(
        (s) => s.data.isSimulating,
        'loading',
        true,
      ),
      isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
          .having((s) => s.data.isSimulating, 'loading', false)
          .having((s) => s.data.simulationResult?.success, 'success', true)
          .having(
            (s) => s.data.simulatedPayerLamportsDelta,
            'payer delta',
            null,
          ),
    ],
    verify: (_) {
      verify(
        mockRpcService.simulateWithDelta(
          address: null,
          simulate: anyNamed('simulate'),
        ),
      ).called(1);
      verify(
        mockRpcService.simulateEncodedTransaction(
          testTransactionBase64,
          inspectAccounts: argThat(isEmpty, named: 'inspectAccounts'),
        ),
      ).called(1);
    },
  );

  for (final action in ['withdraw-bid-refund', 'release-bid-refund']) {
    for (final rent in [0, 1488440, 3000000]) {
      late String fallbackTx;
      blocTest<MarketBloc, MarketState>(
        '$action simulation discloses new token account rent $rent',
        setUp: () {
          fallbackTx = refundTransactionFixture(
            payerAddress: testWalletAddress,
            accountAddress: testMintAccount,
            rent: rent,
            token2022: rent == 3000000,
            versioned: true,
          );
          final response = ApiResponse<UnsignedTxResponse>(
            result: UnsignedTxResponse(tx: fallbackTx),
          );
          when(
            mockApiV2.withdrawBidRefundTx(any),
          ).thenAnswer((_) async => response);
          when(
            mockApiV2.pushBidRefundTx(any),
          ).thenAnswer((_) async => response);
          when(
            mockRpcService.simulateEncodedTransaction(
              any,
              inspectAccounts: anyNamed('inspectAccounts'),
            ),
          ).thenAnswer((_) async => const SimulationResult(success: true));
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        act: (bloc) async {
          final ready = bloc.stream.firstWhere(
            (state) => state is TxFlowReady<MarketPrepData, MarketSuccessData>,
          );
          const amount = MarketPrice(
            rawAmount: 2000000,
            currencyMint: usdcMint,
          );
          bloc.add(
            action == 'withdraw-bid-refund'
                ? const MarketEvent.withdrawBidRefund(amount: amount)
                : const MarketEvent.releaseBidRefund(
                    bidder: 'ORIGINAL_BIDDER',
                    amount: amount,
                  ),
          );
          await ready.timeout(const Duration(seconds: 5));
          bloc.add(const MarketEvent.simulate());
        },
        expect: () => [
          isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>(),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>().having(
            (s) => s.data.isSimulating,
            'simulating',
            true,
          ),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
              .having((s) => s.data.isSimulating, 'simulating', false)
              .having(
                (s) => s.data.tokenAccountRentLamports,
                'account funding excludes priority and both signature fees',
                rent,
              )
              .having(
                (s) => s.data.totalCost.rawAmount,
                'token refund',
                2000000,
              ),
        ],
        verify: (_) {
          verifyNever(mockRpcService.getAccountLamportsForAddresses(any));
          verifyNever(
            mockRpcService.simulateWithDelta(
              address: testWalletAddress,
              simulate: anyNamed('simulate'),
            ),
          );
          verify(
            mockRpcService.simulateEncodedTransaction(
              fallbackTx,
              inspectAccounts: [],
            ),
          ).called(1);
        },
      );
    }
  }

  for (final action in ['withdraw-bid-refund', 'release-bid-refund']) {
    for (final scenario in [
      'new',
      'existing',
      'prefunded',
      'unavailable',
      'failed',
    ]) {
      final before = scenario == 'existing'
          ? 1488440
          : (scenario == 'prefunded' ? 500000 : 0);
      final expectedRent = scenario == 'unavailable' || scenario == 'failed'
          ? null
          : 1488440 - before;
      late String tx;
      blocTest<MarketBloc, MarketState>(
        '$action idempotent associated account rent is accurate when $scenario',
        setUp: () {
          tx = refundTransactionFixture(
            payerAddress: testWalletAddress,
            accountAddress: testMintAccount,
            associated: true,
            versioned: true,
          );
          when(mockRpcService.getAccountLamportsForAddresses(any)).thenAnswer((
            _,
          ) async {
            if (scenario == 'unavailable') throw Exception('RPC unavailable');
            return {testMintAccount: before};
          });
          when(
            mockRpcService.simulateEncodedTransaction(
              any,
              inspectAccounts: anyNamed('inspectAccounts'),
            ),
          ).thenAnswer(
            (_) async => SimulationResult(
              success: scenario != 'failed',
              inspectedAccountLamports: {testMintAccount: 1488440},
            ),
          );
        },
        build: () => MarketBloc(
          mockApi,
          mockApiV2,
          mockWalletManager,
          mockRpcService,
          mockAuthService,
          mockDasApi,
          makeFlow(),
          mockPriceService,
          const FeeConfig(),
          mockMarketplaceConfig,
          mockMarketAccounts,
          mockCurationAttribution,
        ),
        seed: () => TxFlowReady<MarketPrepData, MarketSuccessData>(
          MarketPrepData(
            transactionsBase64: [tx],
            mintAccount: testMintAccount,
            actionType: action,
            flow: AppFlow.auctionRefundWithdraw,
            totalCost: const MarketPrice(
              rawAmount: 2000000,
              currencyMint: usdcMint,
            ),
            estimatedFeeLamports: 5000,
            tokenAccountRentLamports: 9999999,
          ),
        ),
        act: (bloc) => bloc.add(const MarketEvent.simulate()),
        expect: () => [
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
              .having((s) => s.data.isSimulating, 'loading', true)
              .having(
                (s) => s.data.tokenAccountRentLamports,
                'clears stale rent',
                null,
              ),
          isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
              .having((s) => s.data.isSimulating, 'loading', false)
              .having(
                (s) => s.data.tokenAccountRentLamports,
                'rent excluding fees',
                expectedRent,
              ),
        ],
        verify: (_) {
          verify(
            mockRpcService.getAccountLamportsForAddresses([testMintAccount]),
          ).called(1);
          verify(
            mockRpcService.simulateEncodedTransaction(
              tx,
              inspectAccounts: [testMintAccount],
            ),
          ).called(1);
          verifyNever(
            mockRpcService.simulateWithDelta(
              address: anyNamed('address'),
              simulate: anyNamed('simulate'),
            ),
          );
        },
      );
    }
  }

  for (final destination in [null, 'ALTERNATIVE']) {
    blocTest<MarketBloc, MarketState>(
      'withdraw token refund uses the active bidder, currency and destination $destination',
      setUp: () => when(mockApiV2.withdrawBidRefundTx(any)).thenAnswer(
        (_) async => ApiResponse<UnsignedTxResponse>(
          result: UnsignedTxResponse(tx: testTransactionBase64),
        ),
      ),
      build: () => MarketBloc(
        mockApi,
        mockApiV2,
        mockWalletManager,
        mockRpcService,
        mockAuthService,
        mockDasApi,
        makeFlow(),
        mockPriceService,
        const FeeConfig(),
        mockMarketplaceConfig,
        mockMarketAccounts,
        mockCurationAttribution,
      ),
      act: (bloc) => bloc.add(
        MarketEvent.withdrawBidRefund(
          amount: const MarketPrice(
            rawAmount: 2000000,
            currencyMint: 'CURRENCY',
          ),
          destination: destination,
        ),
      ),
      expect: () => [
        isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
        isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
            .having((s) => s.data.actionType, 'action', 'withdraw-bid-refund')
            .having((s) => s.data.flow, 'flow', AppFlow.auctionRefundWithdraw),
      ],
      verify: (_) {
        final request =
            verify(mockApiV2.withdrawBidRefundTx(captureAny)).captured.single
                as WithdrawBidRefundTxRequest;
        expect(request.bidder, testWalletAddress);
        expect(request.mint, 'CURRENCY');
        expect(request.destination, destination);
        verifyNever(mockApiV2.pushBidRefundTx(any));
      },
    );
  }
  blocTest<MarketBloc, MarketState>(
    'withdraw token refund preserves the fallback account signature through confirmation',
    setUp: () {
      final bidder = Ed25519HDPublicKey.fromBase58(testWalletAddress);
      final newAccount = Ed25519HDPublicKey.fromBase58(testMintAccount);
      final compiled =
          Message.only(
            SystemInstruction.createAccount(
              fundingAccount: bidder,
              newAccount: newAccount,
              lamports: 2039280,
              space: 165,
              owner: Ed25519HDPublicKey.fromBase58(TokenProgram.programId),
            ),
          ).compile(
            recentBlockhash: '11111111111111111111111111111111',
            feePayer: bidder,
          );
      final fallbackTx = SignedTx(
        compiledMessage: compiled,
        signatures: [
          Signature(List<int>.filled(64, 0), publicKey: bidder),
          Signature(List<int>.filled(64, 7), publicKey: newAccount),
        ],
      );
      when(mockApiV2.withdrawBidRefundTx(any)).thenAnswer(
        (_) async => ApiResponse<UnsignedTxResponse>(
          result: UnsignedTxResponse(tx: fallbackTx.encode()),
        ),
      );
      when(
        mockWalletManager.signCompiledTx(
          unsignedTx: anyNamed('unsignedTx'),
          additionalSigners: anyNamed('additionalSigners'),
        ),
      ).thenAnswer((call) async {
        final tx = call.namedArguments[#unsignedTx] as SignedTx;
        expect(tx.encode(), fallbackTx.encode());
        return tx;
      });
      when(
        mockRpcService.sendTransaction(any),
      ).thenAnswer((_) async => testSignature);
      when(
        mockRpcService.awaitConfirmationOrThrow(
          any,
          rebroadcast: anyNamed('rebroadcast'),
        ),
      ).thenAnswer((_) async {});
      when(mockApi.checkTx(any)).thenAnswer((_) async => <String, dynamic>{});
    },
    build: () => MarketBloc(
      mockApi,
      mockApiV2,
      mockWalletManager,
      mockRpcService,
      mockAuthService,
      mockDasApi,
      makeFlow(),
      mockPriceService,
      const FeeConfig(),
      mockMarketplaceConfig,
      mockMarketAccounts,
      mockCurationAttribution,
    ),
    act: (bloc) async {
      final ready = bloc.stream.firstWhere(
        (state) => state is TxFlowReady<MarketPrepData, MarketSuccessData>,
      );
      bloc.add(
        const MarketEvent.withdrawBidRefund(
          amount: MarketPrice(rawAmount: 2000000, currencyMint: usdcMint),
        ),
      );
      await ready.timeout(const Duration(seconds: 5));
      final indexed = bloc.stream.firstWhere(
        (state) =>
            state is TxFlowSuccess<MarketPrepData, MarketSuccessData> &&
            state.result.indexed == true,
      );
      bloc.add(const MarketEvent.confirmAndSign());
      await indexed.timeout(const Duration(seconds: 5));
    },
    verify: (_) {
      final request =
          verify(mockApiV2.withdrawBidRefundTx(captureAny)).captured.single
              as WithdrawBidRefundTxRequest;
      expect(request.bidder, testWalletAddress);
      expect(request.mint, usdcMint);
      expect(request.destination, isNull);
      final sent =
          verify(mockRpcService.sendTransaction(captureAny)).captured.single
              as SignedTx;
      expect(sent.compiledMessage.accountKeys[1].toBase58(), testMintAccount);
      expect(sent.signatures[1].bytes, List<int>.filled(64, 7));
      verifyNever(mockRpcService.getLatestBlockhash());
      verifyNever(mockApiV2.pushBidRefundTx(any));
      verify(mockApi.checkTx(any)).called(1);
    },
  );
  blocTest<MarketBloc, MarketState>(
    'SOL refund always returns to the active bidder wallet',
    setUp: () => when(mockApiV2.withdrawBidRefundTx(any)).thenAnswer(
      (_) async => ApiResponse<UnsignedTxResponse>(
        result: UnsignedTxResponse(tx: testTransactionBase64),
      ),
    ),
    build: () => MarketBloc(
      mockApi,
      mockApiV2,
      mockWalletManager,
      mockRpcService,
      mockAuthService,
      mockDasApi,
      makeFlow(),
      mockPriceService,
      const FeeConfig(),
      mockMarketplaceConfig,
      mockMarketAccounts,
      mockCurationAttribution,
    ),
    act: (bloc) => bloc.add(
      const MarketEvent.withdrawBidRefund(
        amount: MarketPrice(
          rawAmount: 2000000000,
          currencyMint: PriceFormatter.solMint,
        ),
        destination: 'ALTERNATIVE',
      ),
    ),
    expect: () => [
      isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
      isA<TxFlowReady<MarketPrepData, MarketSuccessData>>()
          .having((s) => s.data.actionType, 'action', 'withdraw-bid-refund')
          .having((s) => s.data.flow, 'flow', AppFlow.auctionRefundWithdraw),
    ],
    verify: (_) {
      final request =
          verify(mockApiV2.withdrawBidRefundTx(captureAny)).captured.single
              as WithdrawBidRefundTxRequest;
      expect(request.bidder, testWalletAddress);
      expect(request.mint, PriceFormatter.solMint);
      expect(request.destination, isNull);
    },
  );
  for (final message in [
    'Destination token account is frozen',
    'No bid refund available',
  ]) {
    blocTest<MarketBloc, MarketState>(
      'withdraw refund builder 400 surfaces as prepare failure: $message',
      setUp: () {
        observeRefundArtworkSignals();
        when(mockApiV2.withdrawBidRefundTx(any)).thenThrow(
          DioException(
            requestOptions: RequestOptions(
              path: '/tx/auctions/withdraw-bid-refund',
            ),
            type: DioExceptionType.badResponse,
            response: Response(
              requestOptions: RequestOptions(
                path: '/tx/auctions/withdraw-bid-refund',
              ),
              statusCode: 400,
              data: {'message': message},
            ),
          ),
        );
      },
      build: () => MarketBloc(
        mockApi,
        mockApiV2,
        mockWalletManager,
        mockRpcService,
        mockAuthService,
        mockDasApi,
        makeFlow(),
        mockPriceService,
        const FeeConfig(),
        mockMarketplaceConfig,
        mockMarketAccounts,
        mockCurationAttribution,
      ),
      act: (bloc) => bloc.add(
        const MarketEvent.withdrawBidRefund(
          amount: MarketPrice(rawAmount: 42, currencyMint: 'CURRENCY'),
        ),
      ),
      expect: () => [
        isA<TxFlowPreparing<MarketPrepData, MarketSuccessData>>(),
        isA<TxFlowFailure<MarketPrepData, MarketSuccessData>>().having(
          (s) => s.failure.message,
          'message',
          contains(message),
        ),
      ],
      verify: (_) {
        verifyNever(
          mockWalletManager.signCompiledTx(
            unsignedTx: anyNamed('unsignedTx'),
            additionalSigners: anyNamed('additionalSigners'),
          ),
        );
        expect(editedMints, isEmpty);
      },
    );
  }
  // What step-up auth is told each market action is worth. A priced flow keeps
  // its outflow; a flow that gives up the NFT is unknown, because the amount it
  // names is what the other side pays, not what the NFT is worth.
  const cost = MarketPrice(rawAmount: 2000000, currencyMint: 'CURRENCY');
  for (final (flow, actionType, totalCost, expected)
      in <(AppFlow, String, MarketPrice, double?)>[
        (AppFlow.offerAccept, 'accept-offer', cost, null),
        (AppFlow.fixedPriceUpdate, 'update-listing', cost, null),
        (AppFlow.nftBurn, 'burn', MarketPrice.zero(), null),
        (AppFlow.fixedPriceBuy, 'buy', cost, 50.0),
        (AppFlow.offerCreate, 'offer', cost, 50.0),
        (AppFlow.fixedPriceCancel, 'cancel-listing', MarketPrice.zero(), 0.0),
        (AppFlow.auctionSettle, 'settle-auction', MarketPrice.zero(), 0.0),
      ]) {
    final gate = _RecordingAuthGate();
    blocTest<MarketBloc, MarketState>(
      '$actionType is worth $expected to step-up auth',
      setUp: () {
        authGate = gate;
        when(mockPriceService.usdValueOfRaw(any, any)).thenReturn(50.0);
      },
      build: () => MarketBloc(
        mockApi,
        mockApiV2,
        mockWalletManager,
        mockRpcService,
        mockAuthService,
        mockDasApi,
        makeFlow(),
        mockPriceService,
        const FeeConfig(),
        mockMarketplaceConfig,
        mockMarketAccounts,
        mockCurationAttribution,
      ),
      seed: () => TxFlowReady<MarketPrepData, MarketSuccessData>(
        MarketPrepData(
          transactionsBase64: [testTransactionBase64],
          mintAccount: 'MINT',
          actionType: actionType,
          flow: flow,
          totalCost: totalCost,
          estimatedFeeLamports: 5000,
        ),
      ),
      act: (bloc) => bloc.add(const MarketEvent.confirmAndSign()),
      verify: (_) => expect(gate.values, [expected]),
    );
  }

  for (final actionType in [
    'withdraw-bid-refund',
    'recover-bid-refund-deposit',
    'release-sol-bid-refund',
  ]) {
    blocTest<MarketBloc, MarketState>(
      '$actionType acknowledges the transaction without an artwork entry or spending value',
      setUp: () {
        observeRefundArtworkSignals();
        when(
          mockWalletManager.signCompiledTx(
            unsignedTx: anyNamed('unsignedTx'),
            additionalSigners: anyNamed('additionalSigners'),
          ),
        ).thenAnswer(
          (call) async => call.namedArguments[#unsignedTx] as SignedTx,
        );
        when(
          mockRpcService.sendTransaction(any),
        ).thenAnswer((_) async => testSignature);
        when(
          mockRpcService.awaitConfirmationOrThrow(
            any,
            rebroadcast: anyNamed('rebroadcast'),
          ),
        ).thenAnswer((_) async {});
        when(mockApi.checkTx(any)).thenAnswer((_) async => <String, dynamic>{});
      },
      build: () => MarketBloc(
        mockApi,
        mockApiV2,
        mockWalletManager,
        mockRpcService,
        mockAuthService,
        mockDasApi,
        makeFlow(),
        mockPriceService,
        const FeeConfig(),
        mockMarketplaceConfig,
        mockMarketAccounts,
        mockCurationAttribution,
      ),
      seed: () => TxFlowReady<MarketPrepData, MarketSuccessData>(
        MarketPrepData(
          transactionsBase64: [testTransactionBase64],
          mintAccount: 'CURRENCY',
          actionType: actionType,
          flow: AppFlow.auctionRefundWithdraw,
          totalCost: const MarketPrice(
            rawAmount: 2000000,
            currencyMint: 'CURRENCY',
          ),
          estimatedFeeLamports: 5000,
        ),
      ),
      act: (bloc) async {
        final indexed = bloc.stream.firstWhere(
          (state) =>
              state is TxFlowSuccess<MarketPrepData, MarketSuccessData> &&
              state.result.indexed == true,
        );
        bloc.add(const MarketEvent.confirmAndSign());
        await indexed.timeout(const Duration(seconds: 5));
      },
      verify: (_) {
        verify(mockApi.checkTx(any)).called(1);
        verifyNever(mockApi.checkEntry(any));
        verifyNever(mockPriceService.usdValueOfRaw(any, any));
        expect(editedMints, isEmpty);
      },
    );
  }
}

/// Builds a base64-encoded SignedTx with a single self-transfer instruction
/// so it round-trips through `SignedTx.fromBytes` cleanly.
String _buildParseableTxBase64(String walletAddress, {int lamports = 1}) {
  final pubkey = Ed25519HDPublicKey.fromBase58(walletAddress);
  final message = Message.only(
    SystemInstruction.transfer(
      fundingAccount: pubkey,
      recipientAccount: pubkey,
      lamports: lamports,
    ),
  );
  return SignedTx(
    compiledMessage: message.compile(
      recentBlockhash: '11111111111111111111111111111111',
      feePayer: pubkey,
    ),
  ).encode();
}
