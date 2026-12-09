import 'dart:async';
import 'dart:io' show Platform;
import 'dart:isolate';

import 'package:flutter/foundation.dart' show kReleaseMode, visibleForTesting;

/// Test-only switch to force real [Isolate.run] execution inside unit tests so
/// isolate message sendability is verified against the real Dart VM boundary.
@visibleForTesting
bool debugForceIsolateInTests = false;

/// True when running inside `flutter test`, where widget tests execute inside
/// `FakeAsync` and awaiting a real worker isolate's `ReceivePort` hangs.
bool get _isFlutterTest =>
    !debugForceIsolateInTests &&
    !kReleaseMode &&
    Platform.environment.containsKey('FLUTTER_TEST');

/// Runs a top-level or static [callback] with [message] on a background worker
/// isolate so the UI isolate stays free of frame drops.
///
/// Taking `(callback, message)` instead of a zero-arg closure prevents Dart
/// from capturing the caller's enclosing scope (such as `this`, `WalletManager`,
/// `SecureWalletStorage`, or `Completer`s) in the isolate message, which would
/// throw `ArgumentError: Illegal argument in isolate message` at runtime.
///
/// Under `flutter test`, executes inline instead of spawning an OS isolate so
/// `testWidgets` (`FakeAsync`) tests never deadlock waiting on a real
/// `ReceivePort`.
Future<R> runInBackgroundIsolate<M, R>(
  FutureOr<R> Function(M message) callback,
  M message,
) {
  if (_isFlutterTest) {
    return Future<R>.sync(() => callback(message));
  }
  return Isolate.run(() => callback(message));
}
