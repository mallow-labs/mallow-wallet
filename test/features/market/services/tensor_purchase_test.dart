import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_api/mallow_api.dart';
import 'package:mallow_wallet/core/config/remote_config.dart';
import 'package:mallow_wallet/core/crypto/wallet_manager.dart';
import 'package:mallow_wallet/core/data/mallow_tokens.dart';
import 'package:mallow_wallet/core/network/auth_service.dart';
import 'package:mallow_wallet/core/network/solana_rpc_service.dart';
import 'package:mallow_wallet/core/result/app_failure.dart';
import 'package:mallow_wallet/core/security/secure_storage.dart';
import 'package:mallow_wallet/core/security/transaction_auth_gate.dart';
import 'package:mallow_wallet/core/services/transaction_pipeline.dart';
import 'package:mallow_wallet/features/market/services/magic_eden_purchase.dart';
import 'package:mallow_wallet/features/market/services/quoted_purchase.dart';
import 'package:mallow_wallet/features/market/services/tensor_purchase.dart';
import 'package:mocktail/mocktail.dart';
import 'package:solana/encoder.dart';
import 'package:solana/solana.dart';

class _Api extends Mock implements MallowApiV2Client {}

class _Wallet extends Mock implements WalletManager {}

class _Auth extends Mock implements AuthService {}

class _Gate extends Mock implements TransactionAuthGate {}

class _Rpc extends Mock implements SolanaRpcService {}

class _Storage extends Mock implements SecureWalletStorage {}

class _Pipeline extends Mock implements TransactionPipeline {}

// A 15 USDC Core listing with a 5% royalty. The buyer pays the price, the
// royalty and Tensor's 2% in USDC (15.00 + 0.75 + 0.30 = 16.05); mallow's flat
// fee is the buyer's, in SOL, and is part of the SOL total with the network
// fee and rent.
TensorBuyQuote quote({
  String sellerPrice = '15000000',
  String royalty = '750000',
  String total = '16050000',
  String sol = '7554080',
  String usdcBalance = '20000000',
  String solBalance = '1000000000',
}) => TensorBuyQuote(
  orderId: 'listing',
  mintAccount: 'mint',
  seller: 'seller',
  currencyMint: usdcMint,
  currencySymbol: 'USDC',
  currencyDecimals: 6,
  sellerPrice: sellerPrice,
  creatorRoyalty: royalty,
  tensorFee: '300000',
  totalPaymentAmount: total,
  mallowFeeLamports: '5000000',
  networkFeeLamports: '9000',
  rentLamports: '2545080',
  totalSolDebitLamports: sol,
  buyerPaymentBalance: usdcBalance,
  buyerSolBalanceLamports: solBalance,
);

DioException refused(int status, String message) {
  final request = RequestOptions(path: '/tx/tensor/buy');
  return DioException(
    requestOptions: request,
    response: Response(
      requestOptions: request,
      statusCode: status,
      data: {
        'error': {'message': message},
      },
    ),
  );
}

void main() {
  group('quote terms', () {
    test('unavailable reasons map to copy; free-form text never shows', () {
      const generic = 'This listing is not available for in-app purchase.';
      for (final reason in [
        'disabled',
        'no-active-order',
        'Listing is no longer available',
        'Listing has expired',
        'Listing is not available for public purchase',
        'Listing price changed',
        'Not enough USDC to buy this listing',
      ]) {
        final message = tensorUnavailableMessage(reason);
        expect(message, isNot(generic), reason: reason);
      }
      expect(
        tensorUnavailableMessage('You cannot buy your own listing'),
        'You cannot buy your own listing.',
      );
      for (final reason in [
        null,
        '',
        'Tensor purchase simulation failed: InstructionError(2, Custom(6000))',
        'Only Core and compressed NFT Tensor listings can be bought here',
      ]) {
        expect(tensorUnavailableMessage(reason), generic, reason: reason);
      }
    });
    test('the buyer needs the price, the royalty and the fee in USDC', () {
      expect(tensorShortfall(quote()), isNull);
      expect(tensorShortfall(quote(usdcBalance: '16050000')), isNull);
      expect(
        tensorShortfall(quote(usdcBalance: '16049999')),
        'Insufficient USDC balance',
        reason: 'the seller price alone is not enough',
      );
    });
    test('SOL must cover the mallow fee, the network fee and rent', () {
      expect(
        tensorShortfall(quote(solBalance: '7554079')),
        'Insufficient SOL balance',
      );
      expect(tensorShortfall(quote(solBalance: '7554080')), isNull);
    });
    test('only USDC with six decimals is a quote; amounts fail closed', () {
      expect(
        () => validateTensorQuote(quote().copyWith(currencyMint: solMint)),
        throwsA(isA<AppFailure>()),
      );
      expect(
        () => validateTensorQuote(quote().copyWith(currencyDecimals: 9)),
        throwsA(isA<AppFailure>()),
      );
      expect(
        () => validateTensorQuote(quote(sellerPrice: 'NaN')),
        throwsFormatException,
      );
    });
    test('a total that is not the sum of its rows is refused', () {
      expect(
        () => validateTensorQuote(quote(total: '16050001')),
        throwsA(isA<AppFailure>()),
      );
      expect(
        () => validateTensorQuote(quote(royalty: '0', total: '15300000')),
        returnsNormally,
      );
    });
    test('every reviewed term is pinned, balances may refresh', () {
      final q = quote();
      final reviewed = q.toJson();
      for (final field in reviewed.keys.where(
        (k) => !['buyerPaymentBalance', 'buyerSolBalanceLamports'].contains(k),
      )) {
        final changed = Map<String, dynamic>.from(reviewed);
        changed[field] = changed[field] is int ? 7 : 'changed';
        expect(
          () => assertTensorQuoteUnchanged(q, TensorBuyQuote.fromJson(changed)),
          throwsA(isA<AppFailure>()),
          reason: field,
        );
      }
      assertTensorQuoteUnchanged(
        q,
        q.copyWith(buyerPaymentBalance: '1', buyerSolBalanceLamports: '2'),
      );
    });
  });

  group('purchase through the shared flow', () {
    late _Api api;
    late _Wallet wallet;
    late _Auth auth;
    late _Gate gate;
    late _Rpc rpc;
    late _Storage storage;
    late _Pipeline pipeline;
    late QuotedPurchaseCore core;
    late TensorPurchaseService service;
    late Ed25519HDKeyPair key;
    late SignedTx unsigned;
    late TensorReview reviewed;
    late TensorBuyTxResponse built;
    String? journal;

    setUpAll(() {
      registerFallbackValue(const FlowKey.solana(AppFlow.fixedPriceBuy));
      registerFallbackValue(
        const TensorBuyTxRequest(
          buyer: '',
          orderId: '',
          sellerPrice: '',
          totalPaymentAmount: '',
          maxSolDebitLamports: '',
        ),
      );
    });
    setUp(() async {
      api = _Api();
      wallet = _Wallet();
      auth = _Auth();
      gate = _Gate();
      rpc = _Rpc();
      storage = _Storage();
      pipeline = _Pipeline();
      journal = null;
      key = await Ed25519HDKeyPair.fromPrivateKeyBytes(
        privateKey: List<int>.filled(32, 1),
      );
      final msg =
          Message.only(
            SystemInstruction.transfer(
              fundingAccount: key.publicKey,
              recipientAccount: Ed25519HDPublicKey.fromBase58(solMint),
              lamports: 1,
            ),
          ).compile(
            recentBlockhash: '11111111111111111111111111111111',
            feePayer: key.publicKey,
          );
      unsigned = SignedTx(
        signatures: [
          Signature(List<int>.filled(64, 0), publicKey: key.publicKey),
        ],
        compiledMessage: msg,
      );
      registerFallbackValue(unsigned);
      reviewed = TensorReview(quote(), key.address, 'wallet');
      built = TensorBuyTxResponse(
        tx: unsigned.encode(),
        quote: reviewed.quote,
        lastValidBlockHeight: 100,
      );
      when(() => auth.currentAddress).thenReturn(key.address);
      when(() => wallet.getAddress()).thenAnswer((_) async => key.address);
      when(
        () => storage.loadSelectedWalletId(),
      ).thenAnswer((_) async => 'wallet');
      when(
        () => storage.loadPendingMagicEdenPurchase(),
      ).thenAnswer((_) async => journal);
      when(() => storage.storePendingMagicEdenPurchase(any())).thenAnswer((
        call,
      ) async {
        journal = call.positionalArguments.first as String;
      });
      when(() => storage.deletePendingMagicEdenPurchase()).thenAnswer((
        _,
      ) async {
        journal = null;
      });
      when(() => api.quoteTensorBuy('mint', key.address)).thenAnswer(
        (_) async => ApiResponse(
          result: TensorBuyQuoteResponse(
            available: true,
            quote: reviewed.quote,
          ),
        ),
      );
      when(
        () => api.buyTensorTx(any()),
      ).thenAnswer((_) async => ApiResponse(result: built));
      when(
        () => gate.authorize(
          usdValue: any(named: 'usdValue'),
          flow: any(named: 'flow'),
        ),
      ).thenAnswer((_) async => TransactionAuthOutcome.allowed);
      when(
        () => wallet.signCompiledTx(
          unsignedTx: any(named: 'unsignedTx'),
          walletId: any(named: 'walletId'),
          expectedAddress: any(named: 'expectedAddress'),
          ensureActive: any(named: 'ensureActive'),
        ),
      ).thenAnswer((call) async {
        final tx = call.namedArguments[#unsignedTx] as SignedTx;
        return SignedTx(
          signatures: [
            await key.sign(tx.compiledMessage.toByteArray().toList()),
          ],
          compiledMessage: tx.compiledMessage,
        );
      });
      when(() => rpc.finalizedBlockHeight()).thenAnswer((_) async => 90);
      when(() => rpc.sendTransaction(any())).thenAnswer((call) async {
        final tx = call.positionalArguments.first as SignedTx;
        // The durable record must already exist at the broadcast edge.
        expect(PendingPurchase.decode(journal!).signature, tx.id);
        return tx.id;
      });
      when(
        () => rpc.awaitConfirmationOrThrow(
          any(),
          rebroadcast: any(named: 'rebroadcast'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => rpc.transactionStatusWithHistory(any()),
      ).thenAnswer((_) async => null);
      core = QuotedPurchaseCore(wallet, auth, gate, rpc, storage, pipeline);
      service = TensorPurchaseService(api, core);
    });

    Future<void> expectNoSend(Future<Object?> action) async {
      await expectLater(action, throwsA(anything));
      verifyNever(() => rpc.sendTransaction(any()));
      expect(journal, isNull);
    }

    test('a quote is reviewed for this artwork and this buyer', () async {
      final result = await service.review('mint');
      expect(result.buyer, key.address);
      expect(result.quote, reviewed.quote);
      // A quote that names another card is not this card's quote.
      await expectLater(
        service.review('other'),
        throwsA(anything),
        reason: 'no quote is stubbed for another mint',
      );
    });

    test('an unavailable quote surfaces mapped copy', () async {
      for (final reason in ['disabled', 'no-active-order', 'raw logs', null]) {
        when(() => api.quoteTensorBuy('mint', key.address)).thenAnswer(
          (_) async => ApiResponse(
            result: TensorBuyQuoteResponse(available: false, reason: reason),
          ),
        );
        await expectLater(
          service.review('mint'),
          throwsA(
            isA<AppFailure>().having(
              (e) => e.message,
              'message',
              tensorUnavailableMessage(reason),
            ),
          ),
        );
      }
    });

    test('the build names the reviewed price, total and SOL ceiling', () async {
      final signature = await service.buy(reviewed);
      final request =
          verify(() => api.buyTensorTx(captureAny())).captured.single
              as TensorBuyTxRequest;
      expect(request.buyer, key.address);
      expect(request.orderId, 'listing');
      expect(request.sellerPrice, '15000000');
      expect(request.totalPaymentAmount, '16050000');
      expect(request.maxSolDebitLamports, '7554080');
      // Authorized as a purchase, signed once, sent once, journal cleared.
      verify(
        () => gate.authorize(
          usdValue: null,
          flow: const FlowKey.solana(AppFlow.fixedPriceBuy),
        ),
      ).called(1);
      final sent =
          verify(() => rpc.sendTransaction(captureAny())).captured.single
              as SignedTx;
      expect(sent.id, signature);
      expect(
        sent.compiledMessage.toByteArray().toList(),
        unsigned.compiledMessage.toByteArray().toList(),
      );
      expect(journal, isNull);
    });

    test('a built quote that differs from the reviewed one is not signed', () {
      built = TensorBuyTxResponse(
        tx: unsigned.encode(),
        quote: reviewed.quote.copyWith(creatorRoyalty: '750001'),
        lastValidBlockHeight: 100,
      );
      return expectNoSend(service.buy(reviewed)).then((_) {
        verifyNever(
          () => wallet.signCompiledTx(
            unsignedTx: any(named: 'unsignedTx'),
            walletId: any(named: 'walletId'),
            expectedAddress: any(named: 'expectedAddress'),
            ensureActive: any(named: 'ensureActive'),
          ),
        );
      });
    });

    test('a built quote with another mallow fee is not signed', () async {
      built = TensorBuyTxResponse(
        tx: unsigned.encode(),
        quote: reviewed.quote.copyWith(
          mallowFeeLamports: '6000000',
          totalSolDebitLamports: '8554080',
        ),
        lastValidBlockHeight: 100,
      );
      await expectNoSend(service.buy(reviewed));
    });

    test('a refused build explains itself in known copy only', () async {
      for (final (status, message, expected) in [
        (
          409,
          'Listing price changed',
          'The price of this listing changed. Refresh the quote.',
        ),
        (
          409,
          'Listing is no longer available',
          'This artwork is no longer listed on Tensor. Refresh the listing.',
        ),
        (
          400,
          'Not enough USDC to buy this listing',
          'Not enough USDC to buy this listing.',
        ),
        (
          400,
          'Tensor purchase simulation failed: Custom(6000)',
          'This listing is not available for in-app purchase.',
        ),
      ]) {
        when(() => api.buyTensorTx(any())).thenThrow(refused(status, message));
        await expectLater(
          service.buy(reviewed),
          throwsA(
            isA<AppFailure>().having((e) => e.message, 'message', expected),
          ),
          reason: message,
        );
      }
      verifyNever(() => rpc.sendTransaction(any()));
      expect(journal, isNull);
    });

    test('a trade restriction keeps the server\'s own message', () async {
      when(() => api.buyTensorTx(any())).thenThrow(
        refused(403, 'Marketplace actions are disabled for this account.'),
      );
      await expectLater(
        service.buy(reviewed),
        throwsA(isA<DioException>()),
        reason: 'only a 400 or a 409 is a refused build',
      );
    });

    test('a transaction with another signer or fee payer is refused', () async {
      final other = await Ed25519HDKeyPair.fromPrivateKeyBytes(
        privateKey: List<int>.filled(32, 2),
      );
      final msg =
          Message.only(
            SystemInstruction.transfer(
              fundingAccount: other.publicKey,
              recipientAccount: key.publicKey,
              lamports: 1,
            ),
          ).compile(
            recentBlockhash: '11111111111111111111111111111111',
            feePayer: other.publicKey,
          );
      built = TensorBuyTxResponse(
        tx: SignedTx(
          signatures: [
            Signature(List<int>.filled(64, 0), publicKey: other.publicKey),
          ],
          compiledMessage: msg,
        ).encode(),
        quote: reviewed.quote,
        lastValidBlockHeight: 100,
      );
      await expectNoSend(service.buy(reviewed));
    });

    test('a shortfall stops before any build', () async {
      final poor = TensorReview(quote(usdcBalance: '1'), key.address, 'wallet');
      await expectNoSend(service.buy(poor));
      verifyNever(() => api.buyTensorTx(any()));
    });

    test(
      'an ambiguous send keeps the journal and blocks both venues',
      () async {
        when(() => rpc.sendTransaction(any())).thenThrow(Exception('offline'));
        await expectLater(service.buy(reviewed), throwsA(isA<AppFailure>()));
        expect(journal, isNotNull);
        // The journal is one slot across venues: neither may start another.
        await expectLater(service.buy(reviewed), throwsA(isA<AppFailure>()));
        await expectLater(service.review('mint'), throwsA(isA<AppFailure>()));
        final magicEden = MagicEdenPurchaseService.shared(api, core);
        await expectLater(magicEden.review('mint'), throwsA(isA<AppFailure>()));
        expect((await magicEden.pending())!.mintAccount, 'mint');
        verify(() => rpc.sendTransaction(any())).called(1);
        verifyNever(() => api.quoteMagicEdenBuy(any(), any()));
      },
    );

    test('a pending purchase resolves once its transaction lands', () async {
      when(() => rpc.sendTransaction(any())).thenThrow(Exception('offline'));
      await expectLater(service.buy(reviewed), throwsA(isA<AppFailure>()));
      final entry = (await service.pending())!;
      expect(await service.resolve(entry), PurchaseResolution.pending);
      when(
        () => rpc.transactionStatusWithHistory(entry.signature),
      ).thenAnswer((_) async => const SolanaTxStatus(landed: true, err: null));
      expect(await service.resolve(entry), PurchaseResolution.confirmed);
      expect(journal, isNull);
    });
  });
}
