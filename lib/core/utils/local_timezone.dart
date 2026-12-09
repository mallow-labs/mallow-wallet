import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Reads the device's IANA time-zone name from the platform.
///
/// Backed by `TimezoneChannel` on both platforms (`ios/Runner/`,
/// `android/app/src/main/kotlin/com/mallow/wallet/android/`). This exists
/// instead of the `flutter_timezone` package because that plugin's iOS header
/// imports CoreLocation without ever calling it, which autolinks
/// CoreLocation.framework into the app binary and gets the App Store upload
/// rejected with ITMS-90683 — a demand for an `NSLocationWhenInUseUsageDescription`
/// purpose string covering a permission the wallet never requests.
class LocalTimezone {
  const LocalTimezone._();

  static const _channel = MethodChannel('mallow_wallet/timezone');

  static String? _cachedName;

  /// Last successfully resolved IANA zone name, or `null` if not resolved yet.
  static String? get cachedName => _cachedName;

  /// The current IANA zone name, e.g. `America/New_York`.
  ///
  /// Throws [MissingPluginException] on platforms with no native handler
  /// (web, unit tests) and [PlatformException] if the native lookup fails.
  /// Callers are expected to fall back to UTC — see [resolveOrUtc].
  static Future<String> name() async {
    final name = await _channel.invokeMethod<String>('getLocalTimezone');
    if (name == null) {
      throw StateError('Platform returned no timezone name');
    }
    return name;
  }

  /// Lazily resolves and caches the local IANA zone name, falling back to
  /// `'UTC'` when the platform channel is unavailable or fails.
  static Future<String> resolveOrUtc() async {
    final cached = _cachedName;
    if (cached != null) return cached;
    try {
      final resolved = await name();
      _cachedName = resolved;
      return resolved;
    } catch (e) {
      debugPrint(
        '[LocalTimezone] Failed to resolve local timezone, using UTC: $e',
      );
      return 'UTC';
    }
  }
}
