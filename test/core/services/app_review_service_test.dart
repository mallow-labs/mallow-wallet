import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/core/services/app_review_service.dart';
import 'package:mallow_wallet/core/services/preferences_service.dart';
import 'package:mallow_wallet/di.dart';
import 'package:mallow_wallet/shared/theme/mallow_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The rating prompt is a one-shot the OS rations and never acknowledges, so
/// the rules that matter are about not wasting it: once per device, only at a
/// moment the user can see it, and never at the cost of the transaction that
/// triggered it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<PreferencesService> freshPrefs([
    Map<String, Object> initial = const {},
  ]) async {
    SharedPreferences.setMockInitialValues(initial);
    return PreferencesService.create();
  }

  group('the first successful transaction', () {
    test('asks for a rating, once', () async {
      final prefs = await freshPrefs();
      var requests = 0;
      final service = AppReviewService.forTest(
        prefs,
        requestReview: () async => requests++,
      );

      service.onTransactionSucceeded();
      await pumpEventQueue();
      expect(requests, 1);
      expect(prefs.appReviewRequested, isTrue);

      service.onTransactionSucceeded();
      service.onTransactionSucceeded();
      await pumpEventQueue();
      expect(requests, 1);
    });

    test('is not asked again after a restart', () async {
      final prefs = await freshPrefs({'pref_app_review_requested': true});
      var requests = 0;
      final service = AppReviewService.forTest(
        prefs,
        requestReview: () async => requests++,
      );

      service.onTransactionSucceeded();
      await pumpEventQueue();

      expect(requests, 0);
    });

    test('two confirmations in the same moment ask once', () async {
      final prefs = await freshPrefs();
      var requests = 0;
      final service = AppReviewService.forTest(
        prefs,
        requestReview: () async => requests++,
      );

      // A batch confirms its transactions back to back.
      service.onTransactionSucceeded();
      service.onTransactionSucceeded();
      await pumpEventQueue();

      expect(requests, 1);
    });

    testWidgets('waits for the success step before asking', (tester) async {
      var requests = 0;
      final service = AppReviewService.forTest(
        await freshPrefs(),
        requestReview: () async => requests++,
        promptDelay: AppReviewService.promptDelay,
      );

      service.onTransactionSucceeded();
      await tester.pump(
        AppReviewService.promptDelay - const Duration(milliseconds: 1),
      );
      expect(requests, 0);

      await tester.pump(const Duration(milliseconds: 1));
      expect(requests, 1);
    });
  });

  group('a moment the user cannot see the prompt', () {
    test(
      'is skipped and leaves the request for the next transaction',
      () async {
        final prefs = await freshPrefs();
        var requests = 0;
        var canPrompt = false;
        final service = AppReviewService.forTest(
          prefs,
          requestReview: () async => requests++,
          canPrompt: () => canPrompt,
        );

        service.onTransactionSucceeded();
        await pumpEventQueue();
        expect(requests, 0);
        expect(prefs.appReviewRequested, isFalse);

        canPrompt = true;
        service.onTransactionSucceeded();
        await pumpEventQueue();
        expect(requests, 1);
      },
    );

    testWidgets('leaving the app during the wait cancels this attempt only', (
      tester,
    ) async {
      final prefs = await freshPrefs();
      var requests = 0;
      var canPrompt = true;
      final service = AppReviewService.forTest(
        prefs,
        requestReview: () async => requests++,
        canPrompt: () => canPrompt,
        promptDelay: AppReviewService.promptDelay,
      );

      service.onTransactionSucceeded();
      canPrompt = false; // backgrounded, or the lock screen came up
      await tester.pump(AppReviewService.promptDelay);
      expect(requests, 0);
      expect(prefs.appReviewRequested, isFalse);

      canPrompt = true;
      service.onTransactionSucceeded();
      await tester.pump(AppReviewService.promptDelay);
      expect(requests, 1);
    });
  });

  group('a device with no review API', () {
    test('is not marked as asked, so a later transaction retries', () async {
      final prefs = await freshPrefs();
      var requests = 0;
      var available = false;
      final service = AppReviewService.forTest(
        prefs,
        requestReview: () async {
          requests++;
          if (!available) throw StateError('In-App Review API unavailable');
        },
      );

      service.onTransactionSucceeded();
      await pumpEventQueue();
      expect(requests, 1);
      expect(prefs.appReviewRequested, isFalse);

      available = true;
      service.onTransactionSucceeded();
      await pumpEventQueue();
      expect(requests, 2);
      expect(prefs.appReviewRequested, isTrue);
    });
  });

  group('inside a signing flow', () {
    test('a check that throws never reaches the caller', () async {
      final service = AppReviewService.forTest(
        await freshPrefs(),
        requestReview: () async {},
        canPrompt: () => throw StateError('no binding'),
      );

      expect(service.onTransactionSucceeded, returnsNormally);
    });

    test('notifyTransactionSucceeded is a no-op without DI', () {
      expect(sl.isRegistered<AppReviewService>(), isFalse);
      expect(notifyTransactionSucceeded, returnsNormally);
    });

    test('notifyTransactionSucceeded reaches the registered service', () async {
      var requests = 0;
      sl.registerSingleton<AppReviewService>(
        AppReviewService.forTest(
          await freshPrefs(),
          requestReview: () async => requests++,
        ),
      );
      addTearDown(sl.unregister<AppReviewService>);

      notifyTransactionSucceeded();
      await pumpEventQueue();

      expect(requests, 1);
    });
  });

  group('the Review control', () {
    test('opens the store and reports whether it opened', () async {
      var opened = 0;
      var nativePrompts = 0;
      final service = AppReviewService.forTest(
        await freshPrefs(),
        requestReview: () async => nativePrompts++,
        openReviewPage: () async {
          opened++;
          return true;
        },
      );

      expect(await service.openReviewPage(), isTrue);
      expect(opened, 1);
      // The rationed prompt is never what a tap gets.
      expect(nativePrompts, 0);
    });
  });

  group('the dApp Store review ask', () {
    Future<void> openSheet(
      WidgetTester tester,
      Future<bool> Function() openReviewPage,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: MallowTheme.lightTheme,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => askForDappStoreReview(
                  context,
                  openReviewPage: openReviewPage,
                ),
                child: const Text('ask'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('ask'));
      await tester.pumpAndSettle();
      // Past the sheet's entrance tap guard, which swallows early taps.
      await tester.pump(const Duration(milliseconds: 200));
    }

    testWidgets('confirming opens the dApp Store listing', (tester) async {
      var opened = 0;
      await openSheet(tester, () async {
        opened++;
        return true;
      });
      expect(find.text('Enjoying mallow?'), findsOneWidget);

      await tester.tap(find.text('Write a review'));
      await tester.pumpAndSettle();

      expect(opened, 1);
      expect(find.text("Couldn't open the store"), findsNothing);
    });

    testWidgets('Not now opens nothing', (tester) async {
      var opened = 0;
      await openSheet(tester, () async {
        opened++;
        return true;
      });

      await tester.tap(find.text('Not now'));
      await tester.pumpAndSettle();

      expect(find.text('Enjoying mallow?'), findsNothing);
      expect(opened, 0);
    });

    testWidgets('a listing that does not open says so', (tester) async {
      await openSheet(tester, () async => false);

      await tester.tap(find.text('Write a review'));
      await tester.pump();

      expect(find.text("Couldn't open the store"), findsOneWidget);
    });
  });
}
