import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:in_app_review/in_app_review.dart';
import 'package:injectable/injectable.dart';

import '../../di.dart';
import '../../shared/widgets/app_snack_bar.dart';
import '../../shared/widgets/confirm_sheet.dart';
import '../../shared/widgets/force_upgrade_overlay.dart';
import '../observability/app_logger.dart';
import '../router/app_router.dart';
import '../security/app_lock_bloc.dart';
import 'preferences_service.dart';

/// Store reviews: the "Review" control, and the one-time rating prompt after
/// a user's first successful transaction.
///
/// These are two different mechanisms on purpose:
///
/// - **Asked for by the user** ([openReviewPage]) opens the store, which always
///   does something.
/// - **Asked for by the app** ([onTransactionSucceeded]) uses the native rating
///   prompt (StoreKit on iOS, Play In-App Review on Android). The OS decides
///   whether that prompt shows and never says which way it went, so it must
///   never sit behind a control the user taps. The Solana dApp Store has no
///   native prompt, so its build asks with the app's own sheet instead
///   ([askForDappStoreReview]), whose confirm opens the listing.
@lazySingleton
class AppReviewService {
  AppReviewService(this._prefs)
    : _prompt = _requestReviewForThisStore,
      _openReviewPage = _openStoreReviewPage,
      _canPrompt = _appIsInFrontAndUnlocked,
      _delay = promptDelay;

  /// Test seam: replaces the rating prompt, the store launch, the "is this a
  /// moment to interrupt" check and the delay.
  @visibleForTesting
  AppReviewService.forTest(
    this._prefs, {
    required Future<void> Function() requestReview,
    Future<bool> Function()? openReviewPage,
    bool Function()? canPrompt,
    Duration promptDelay = Duration.zero,
  }) : _prompt = requestReview,
       _delay = promptDelay,
       _openReviewPage = openReviewPage ?? (() async => false),
       _canPrompt = canPrompt ?? (() => true);

  /// How long after a transaction confirms the prompt is requested. The flow
  /// that sent it is still drawing its success step at that moment; the delay
  /// lets the user see their transaction succeed before anything covers it.
  static const promptDelay = Duration(seconds: 2);

  static const _tag = 'AppReview';

  final PreferencesService _prefs;
  final Future<void> Function() _prompt;
  final Future<bool> Function() _openReviewPage;
  final bool Function() _canPrompt;
  final Duration _delay;

  Timer? _scheduled;
  bool _requesting = false;

  /// Open this build's store where it takes a review: the App Store's review
  /// composer on iOS, the Play or Solana dApp Store listing on Android.
  /// Returns whether it opened.
  Future<bool> openReviewPage() => _openReviewPage();

  /// A transaction the wallet sent has confirmed. The first time this is
  /// called on a device, ask for a rating; every later call does nothing.
  ///
  /// "First" is the first one seen since this prompt existed, so someone who
  /// was already transacting before they updated is asked after their next
  /// transaction. Nothing on the device records the ones before.
  ///
  /// Skipped — and left for the next transaction — when the app is not in
  /// front or is locked: a prompt requested then is either dropped by the OS
  /// or lands on the lock screen, and the one request would be spent on it.
  ///
  /// Never throws and never blocks: it is called from inside signing flows.
  void onTransactionSucceeded() {
    try {
      if (_prefs.appReviewRequested || _requesting) return;
      if (_scheduled?.isActive ?? false) return;
      if (!_canPrompt()) return;
      _scheduled = Timer(_delay, () => unawaited(_request()));
    } catch (e) {
      AppLogger.warn(_tag, 'could not schedule the rating prompt: $e');
    }
  }

  Future<void> _request() async {
    if (_requesting) return;
    _requesting = true;
    try {
      if (_prefs.appReviewRequested || !_canPrompt()) return;
      // Written before the request, not after: on Android the call returns
      // only once the dialog closes, and a process killed while it is up must
      // not ask again on the next launch.
      await _prefs.setAppReviewRequested(true);
      try {
        await _prompt();
      } catch (e) {
        // No review API on this device (no Play Store, an unsupported OS), or
        // no screen to put the dApp Store sheet on. Nothing was shown, so the
        // next transaction may try again.
        AppLogger.warn(_tag, 'the rating prompt is unavailable: $e');
        await _prefs.setAppReviewRequested(false);
      }
    } catch (e) {
      AppLogger.warn(_tag, 'could not request the rating prompt: $e');
    } finally {
      _requesting = false;
    }
  }
}

Future<bool> _openStoreReviewPage() =>
    openStoreListing(urlLoader: storeReviewUrl);

Future<void> _requestReviewForThisStore() async {
  if (!await isDappStoreBuild()) return InAppReview.instance.requestReview();
  final context = AppRoutes.rootNavigatorKey.currentContext;
  if (context == null || !context.mounted) {
    throw StateError('no screen to show the review sheet on');
  }
  await askForDappStoreReview(context, openReviewPage: _openStoreReviewPage);
}

/// The dApp Store build's rating ask: the app's own sheet, because the store
/// has no native prompt. Confirming opens the dApp Store listing through
/// [openReviewPage]; a listing that does not open says so, since unlike the
/// native prompt this one was seen and answered.
Future<void> askForDappStoreReview(
  BuildContext context, {
  required Future<bool> Function() openReviewPage,
}) async {
  final write = await showConfirmSheet(
    context,
    title: 'Enjoying mallow?',
    message:
        'A review on the Solana dApp Store helps other people find mallow.',
    confirmLabel: 'Write a review',
    cancelLabel: 'Not now',
  );
  if (write != true) return;
  final opened = await openReviewPage();
  if (opened || !context.mounted) return;
  AppSnackBar.show(
    context,
    "Couldn't open the store",
    type: AppSnackBarType.error,
  );
}

/// Whether the user is looking at the app and can use it. Anything the check
/// cannot establish reads as "no": a missed prompt is retried on the next
/// transaction, a prompt over the lock screen is not undone.
bool _appIsInFrontAndUnlocked() {
  try {
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return false;
    }
    if (!sl.isRegistered<AppLockBloc>()) return false;
    return sl<AppLockBloc>().state is AppLockStateUnlocked;
  } catch (_) {
    return false;
  }
}

/// Tell [AppReviewService] a transaction confirmed. Fire-and-forget, safe to
/// call from a signing primitive: no-ops when DI isn't configured, and
/// swallows every failure, because the transaction it reports has already
/// succeeded and nothing here may turn that into an error.
void notifyTransactionSucceeded() {
  try {
    if (!sl.isRegistered<AppReviewService>()) return;
    sl<AppReviewService>().onTransactionSucceeded();
  } catch (_) {
    // See above: never surface into the flow that signed.
  }
}
