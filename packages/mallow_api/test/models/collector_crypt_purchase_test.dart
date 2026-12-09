import 'package:dio/dio.dart';
import 'package:mallow_api/mallow_api.dart';
import 'package:test/test.dart';

void main() {
  const quoteJson = {
    'orderId': 'listing',
    'mintAccount': 'mint',
    'seller': 'seller',
    'currencyMint': 'usdc',
    'currencySymbol': 'USDC',
    'currencyDecimals': 6,
    'price': '18446744073709551615',
    'marketplaceFee': '300000',
    'mallowFeeLamports': '5000000',
    'networkFeeLamports': '9000',
    'rentLamports': '2545080',
    'totalSolDebitLamports': '7554080',
    'buyerPaymentBalance': '18446744073709551615',
    'buyerSolBalanceLamports': '1000000000',
  };
  test('quote and transaction parse exact amounts and confirmation window', () {
    final body = CollectorCryptBuyTxResponse.fromJson({
      'tx': 'base64',
      'quote': quoteJson,
      'lastValidBlockHeight': 500000000,
    });
    expect(body.quote.price, '18446744073709551615');
    expect(body.quote.buyerPaymentBalance, '18446744073709551615');
    expect(body.quote.mallowFeeLamports, '5000000');
    expect(body.quote.totalSolDebitLamports, '7554080');
    expect(body.quote.currencyDecimals, 6);
    expect(body.lastValidBlockHeight, 500000000);
  });
  test('unavailable listings need no quote', () {
    final result = CollectorCryptBuyQuoteResponse.fromJson({
      'available': false,
      'reason': 'no-active-order',
    });
    expect(result.quote, isNull);
    expect(result.reason, 'no-active-order');
  });
  test('client uses v3 paths, query keys, and the exact price', () async {
    final requests = <RequestOptions>[];
    final dio = Dio()
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            requests.add(request);
            final Object result;
            if (request.method == 'GET') {
              result = {'available': true, 'quote': quoteJson};
            } else if (request.path.endsWith('/buy')) {
              result = {'tx': 'base64', 'quote': quoteJson, 'lastValidBlockHeight': 500000000};
            } else {
              result = {'tx': 'cancel'};
            }
            handler.resolve(
              Response(requestOptions: request, statusCode: 200, data: {'result': result}),
            );
          },
        ),
      );
    final client = MallowApiV2Client(dio, baseUrl: 'https://api.example.com');
    final response = await client.quoteCollectorCryptBuy('mint', 'buyer');
    expect(response.result.quote!.price, '18446744073709551615');
    expect(requests.last.uri.path, '/v3/collector-crypt/quote');
    expect(requests.last.queryParameters, {'mintAccount': 'mint', 'buyer': 'buyer'});

    await client.buyCollectorCryptTx(
      const CollectorCryptBuyTxRequest(
        buyer: 'buyer',
        orderId: 'listing',
        price: '18446744073709551615',
        maxSolDebitLamports: '7554080',
      ),
    );
    expect(requests.last.uri.path, '/v3/tx/collector-crypt/buy');
    expect(requests.last.data, {
      'buyer': 'buyer',
      'orderId': 'listing',
      'price': '18446744073709551615',
      'maxSolDebitLamports': '7554080',
    });

    final cancel = await client.delistCollectorCryptTx(
      const CollectorCryptDelistTxRequest(seller: 'seller', asset: 'mint'),
    );
    expect(cancel.result.tx, 'cancel');
    expect(requests.last.uri.path, '/v3/tx/collector-crypt/delist');
    // An absent blockhash goes out as null: the server supplies one.
    expect(requests.last.data, {'seller': 'seller', 'asset': 'mint', 'blockhash': null});
    dio.close();
  });
}
