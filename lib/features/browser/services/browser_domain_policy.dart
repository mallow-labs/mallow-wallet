import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:public_suffix/public_suffix.dart';

import '../../../core/utils/background_isolate.dart';

/// The bundled public suffix rules include private hosting domains. Until the
/// asset is ready, keep the full host visible and allow only exact-host icons.
class BrowserDomainPolicy {
  BrowserDomainPolicy._();

  static final _trailingDots = RegExp(r'\.+$');
  static const _maxCacheEntries = 256;
  static final Map<String, String> _cache = <String, String>{};

  static SuffixRules? _rules;
  static Future<void>? _loading;

  static Future<void> initialize() => _loading ??= _load();

  static Future<void> _load() async {
    try {
      final raw = await rootBundle.loadString(
        'assets/data/public_suffix_list.dat',
      );
      _rules = await runInBackgroundIsolate(SuffixRules.fromString, raw);
      _cache.clear();
    } catch (_) {
      _rules = null;
    }
  }

  @visibleForTesting
  static void resetForTesting() {
    _rules = null;
    _loading = null;
    _cache.clear();
  }

  static String registrableDomain(String host) {
    final normalized = host.toLowerCase().replaceAll(_trailingDots, '');
    final rules = _rules;
    if (normalized.isEmpty || rules == null) return normalized;
    final cached = _cache[normalized];
    if (cached != null) return cached;
    String result;
    try {
      final parsed = PublicSuffix(
        url: Uri(scheme: 'https', host: normalized),
        suffixRules: rules,
      );
      if (!parsed.hasKnownSuffix() || parsed.domain == null) {
        result = normalized;
      } else {
        // PublicSuffix decodes punycode; retain the spelling of the native host
        // that the address bar and WebView use while taking its label count.
        final labels = normalized.split('.');
        final count = parsed.domain!.split('.').length;
        result = labels.sublist(labels.length - count).join('.');
      }
    } catch (_) {
      result = normalized;
    }
    if (_cache.length >= _maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
    _cache[normalized] = result;
    return result;
  }
}
