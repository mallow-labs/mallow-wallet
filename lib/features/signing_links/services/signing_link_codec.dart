import 'dart:convert';

import '../../browser/models/dapp_request.dart';
import '../../browser/services/dapp_request_coordinator.dart'
    show kMaxSolanaBatch;
import '../models/signing_link.dart';
import 'signing_link_crypto.dart';

/// A signing link's request as the browser's coordinator takes it, and the
/// way back: [result] turns the coordinator's answer into the one the app
/// expects. The coordinator owns every check, review and signature.
class SigningLinkCall {
  const SigningLinkCall({
    required this.method,
    required this.params,
    required this.result,
  });
  final String method;
  final Map<String, Object?> params;
  final Map<String, Object?> Function(Map<Object?, Object?> result) result;
}

/// The longest base58 text a transaction can be. A transaction is at most
/// 1232 bytes, and base58 never takes more than 1.37 characters a byte.
const _maxTransactionText = 1700;

/// Translates the decrypted [payload] of a [method] link into a coordinator
/// request for the connection's [address] on [chain]. Throws a
/// [DappException] for a payload this wallet will not answer.
///
/// The link format carries bytes as base58; the coordinator takes base64.
SigningLinkCall decodeSigningLinkRequest({
  required SigningLinkMethod method,
  required Map<String, Object?> payload,
  required String address,
  required String chain,
}) {
  final account = {'account': address, 'chain': chain};
  switch (method) {
    case SigningLinkMethod.signTransaction:
      return SigningLinkCall(
        method: 'signTransaction',
        params: {
          'transaction': _transaction(payload['transaction']),
          ...account,
        },
        result: (result) => {'transaction': _base58(result['transaction'])},
      );
    case SigningLinkMethod.signAllTransactions:
      final transactions = payload['transactions'];
      if (transactions is! List ||
          transactions.isEmpty ||
          transactions.length > kMaxSolanaBatch) {
        throw const DappException(
          -32602,
          'A batch must contain 1 to $kMaxSolanaBatch transactions',
        );
      }
      return SigningLinkCall(
        method: 'signAllTransactions',
        params: {
          'transactions': [
            for (final transaction in transactions) _transaction(transaction),
          ],
          ...account,
        },
        result: (result) => {
          'transactions': [
            for (final transaction in result['transactions']! as List)
              _base58(transaction),
          ],
        },
      );
    case SigningLinkMethod.signAndSendTransaction:
      final options = payload['sendOptions'];
      return SigningLinkCall(
        method: 'signAndSendTransaction',
        params: {
          'transaction': _transaction(payload['transaction']),
          ...account,
          'options': ?options,
        },
        result: (result) => {'signature': result['signature']},
      );
    case SigningLinkMethod.signMessage:
      final message = payload['message'];
      if (message is! String || message.isEmpty) {
        throw const DappException(-32602, 'Invalid message');
      }
      return SigningLinkCall(
        method: 'signMessage',
        params: {'message': _base64(message, 'Invalid message'), ...account},
        result: (result) => {'signature': _base58(result['signature'])},
      );
    case SigningLinkMethod.connect:
    case SigningLinkMethod.disconnect:
      throw const DappException(-32601, 'Unsupported method');
  }
}

String _transaction(Object? value) {
  if (value is! String || value.isEmpty || value.length > _maxTransactionText) {
    throw const DappException(-32602, 'Invalid transaction');
  }
  return _base64(value, 'Invalid transaction');
}

String _base64(String base58, String error) {
  try {
    return base64Encode(base58Decode(base58));
  } on FormatException {
    throw DappException(-32602, error);
  }
}

String _base58(Object? base64) => base58Encode(base64Decode(base64! as String));
