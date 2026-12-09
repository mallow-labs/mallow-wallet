import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mallow_api/mallow_api.dart' as api;
import 'package:mallow_wallet/core/services/preferences_service.dart';
import 'package:mallow_wallet/core/services/push_notification_service.dart';
import 'package:mallow_wallet/di.dart';
import 'package:mallow_wallet/features/notifications/screens/notifications_screen.dart';
import 'package:mallow_wallet/features/notifications/services/notifications_bloc.dart';
import 'package:mallow_wallet/shared/theme/mallow_theme.dart';
import 'package:mallow_wallet/shared/utils/notification_link.dart';
import 'package:mallow_wallet/shared/widgets/mallow_svg_icon.dart';
import 'package:mocktail/mocktail.dart';

class _MockBloc extends MockBloc<NotificationsEvent, NotificationsState>
    implements NotificationsBloc {}

class _MockPrefs extends Mock implements PreferencesService {}

class _MockPush extends Mock implements PushNotificationService {}

const _message =
    'New API terms took effect on 31 January 2027. You can choose whether '
    'your profile appears in the mallow API.';

/// Runs the route and sheet transitions out.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
}

/// The notice that the terms are changing: the same words as the webapp's row,
/// and a tap opens the terms page on the web, which has no screen here.
void main() {
  group('terms updated contents', () {
    NotificationContents contentsOf(Map<String, dynamic> data) =>
        NotificationContentHelper.getContents(
          api.NotificationType.termsUpdated,
          data,
        );

    test('wire value 54 decodes to termsUpdated', () {
      final item = api.NotificationItem.fromJson({
        'id': 1,
        'type': 54,
        'data': {'effectiveDate': '2027-01-31'},
        'createdAt': DateTime.utc(2026).toIso8601String(),
      });
      expect(item.type, api.NotificationType.termsUpdated);
    });

    test('names the effective day and links to the terms', () {
      final contents = contentsOf({'effectiveDate': '2027-01-31'});
      expect(contents.title, "We've updated our terms");
      expect(contents.message, _message);
      expect(contents.linkLabel, 'Read the terms');
      expect(
        resolveNotificationLink(contents.linkPath),
        'https://mallow.art/terms.html',
      );
    });

    test('a day it cannot read is shown as stored', () {
      expect(
        contentsOf({'effectiveDate': '2027-02-30'}).message,
        startsWith('New API terms took effect on 2027-02-30. '),
      );
      expect(
        contentsOf(const {}).message,
        startsWith('New API terms took effect on . '),
      );
    });
  });

  group('terms updated row', () {
    late List<MethodCall> launches;

    setUp(() async {
      await sl.reset();
      final bloc = _MockBloc();
      whenListen(
        bloc,
        const Stream<NotificationsState>.empty(),
        initialState: NotificationsState.loaded(
          notifications: [
            api.NotificationItem(
              id: 1,
              type: api.NotificationType.termsUpdated,
              data: const {'effectiveDate': '2027-01-31'},
              createdAt: DateTime.utc(2026),
            ),
          ],
        ),
      );

      // The first visit explains notifications in a sheet; the test dismisses it.
      final prefs = _MockPrefs();
      when(() => prefs.hasPromptedForPushPermission).thenReturn(false);
      when(
        () => prefs.setHasPromptedForPushPermission(any()),
      ).thenAnswer((_) async {});

      sl
        ..registerFactory<NotificationsBloc>(() => bloc)
        ..registerSingleton<PreferencesService>(prefs)
        ..registerSingleton<PushNotificationService>(_MockPush());

      launches = [];
      const channel = MethodChannel('plugins.flutter.io/url_launcher');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            launches.add(call);
            return true;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
    });

    tearDown(() async {
      await sl.reset();
    });

    testWidgets('renders under the bell and opens the terms page', (
      tester,
    ) async {
      final router = GoRouter(
        routes: [
          GoRoute(path: '/', builder: (_, _) => const NotificationsScreen()),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(
        MaterialApp.router(theme: MallowTheme.lightTheme, routerConfig: router),
      );
      await _settle(tester);
      await tester.tap(find.text('Not now'));
      await _settle(tester);

      expect(find.text("We've updated our terms"), findsOneWidget);
      expect(find.text(_message), findsOneWidget);
      expect(find.text('Read the terms'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) => w is MallowSvgIcon && w.assetPath == 'assets/icons/bell.svg',
        ),
        findsOneWidget,
      );

      await tester.tap(find.text("We've updated our terms"));
      await _settle(tester);

      expect(
        launches.map((call) => call.arguments.toString()).join(),
        contains('https://mallow.art/terms.html'),
      );
    });
  });
}
