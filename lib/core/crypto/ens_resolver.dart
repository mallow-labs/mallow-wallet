import 'package:dio/dio.dart';

import '../network/kept_alive_http.dart';
import '../observability/app_logger.dart';

/// Resolves `.eth` ENS (Ethereum Name Service) domains to Ethereum addresses.
///
/// The Ethereum counterpart to [SnsResolver]: uses the public ENSIdeas API,
/// which handles forward resolution including offchain (CCIP-read) and wildcard
/// resolvers that a naive on-chain registry lookup would miss. Returned
/// addresses are EIP-55 checksummed.
class EnsResolver {
  const EnsResolver._();

  static const _baseUrl = 'https://api.ensideas.com';
  static const _cacheTtl = Duration(minutes: 5);

  static final Dio _dio = keptAliveDio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 10),
    ),
  );
  static const _maxCacheEntries = 64;
  static final Map<String, ({String address, DateTime cachedAt})> _cache = {};

  /// Check if an input looks like a .eth domain.
  static bool isEthDomain(String input) {
    final trimmed = input.trim().toLowerCase();
    return trimmed.endsWith('.eth') && trimmed.length > 4;
  }

  /// Resolve a .eth domain to an Ethereum address.
  ///
  /// Returns the address or null if resolution fails (not found or network
  /// error).
  ///
  /// [fresh] skips the cache: the read a send makes just before it signs.
  static Future<String?> resolve(String domain, {bool fresh = false}) async {
    final trimmed = domain.trim().toLowerCase();
    final cached = _cache[trimmed];
    if (!fresh &&
        cached != null &&
        DateTime.now().difference(cached.cachedAt) < _cacheTtl) {
      return cached.address;
    }

    try {
      final response = await _dio.get<Map<String, dynamic>>(
        '$_baseUrl/ens/resolve/$trimmed',
      );

      final result = response.data?['address'] as String?;
      final resolved = (result != null && result.isNotEmpty) ? result : null;
      // A miss is not cached: the name may be registered a moment later.
      if (resolved != null) {
        _cache.remove(trimmed);
        if (_cache.length >= _maxCacheEntries) {
          _cache.remove(_cache.keys.first);
        }
        _cache[trimmed] = (address: resolved, cachedAt: DateTime.now());
      }
      return resolved;
    } catch (e) {
      AppLogger.warn('EnsResolver', 'Failed to resolve $domain: $e');
      return null;
    }
  }
}
