import 'dart:async';

import 'package:bloc_test/bloc_test.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_api/mallow_api.dart' as api;
import 'package:mallow_wallet/core/analytics/analytics_service.dart';
import 'package:mallow_wallet/core/network/auth_service.dart';
import 'package:mallow_wallet/core/services/preferences_service.dart';
import 'package:mallow_wallet/core/session/session_manager.dart';
import 'package:mallow_wallet/di.dart';
import 'package:mallow_wallet/features/cast/services/cast_bloc.dart';
import 'package:mallow_wallet/features/curations/data/curation_repository.dart';
import 'package:mallow_wallet/features/portfolio/services/portfolio_bloc.dart';
import 'package:mallow_wallet/features/profile/screens/curation_screen.dart';
import 'package:mallow_wallet/shared/theme/mallow_theme.dart';
import 'package:mallow_wallet/shared/widgets/mallow_refresh_indicator.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

class MockAuthService extends Mock implements AuthService {}

class MockSessionManager extends Mock implements SessionManager {}

class MockCastBloc extends MockBloc<CastEvent, CastState> implements CastBloc {}

class MockCurationRepository extends Mock implements CurationRepository {}

/// The heart in the options sheet is the curation's like on the server, not a
/// note on this device.
void main() {
  const id = 'curation-1';
  const viewer = 'wallet-viewer';
  const group = ArtGroup(
    id: id,
    type: ArtGroupType.curation,
    name: 'My Curation',
    thumbnailUrl: null,
    artworkCount: 0,
  );

  late MockAuthService auth;
  late MockSessionManager session;
  late MockCurationRepository repo;
  late PreferencesService prefs;

  void register<T extends Object>(T instance) {
    if (sl.isRegistered<T>()) sl.unregister<T>();
    sl.registerFactory<T>(() => instance);
  }

  api.CurationLikes state(int likes, {required bool isLiked}) =>
      api.CurationLikes(likes: likes, isLiked: isLiked);

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await PreferencesService.create();
    auth = MockAuthService();
    session = MockSessionManager();
    repo = MockCurationRepository();
    final cast = MockCastBloc();

    when(() => auth.isFollowing(any())).thenReturn(false);
    when(() => auth.currentAddress).thenReturn(viewer);
    when(auth.canSendBackgroundSignedRead).thenAnswer((_) async => true);
    when(() => session.sessionAddresses).thenReturn(const {viewer});
    when(() => session.isProfileMode).thenReturn(true);
    whenListen(
      cast,
      const Stream<CastState>.empty(),
      initialState: const CastState.idle(),
    );

    register<PreferencesService>(prefs);
    register<AnalyticsService>(
      AnalyticsService(Dio(), prefs, const FlutterSecureStorage()),
    );
    register<AuthService>(auth);
    register<SessionManager>(session);
    register<CastBloc>(cast);
    register<CurationRepository>(repo);
  });

  tearDown(() async {
    await sl.reset();
  });

  Future<void> pumpScreen(
    WidgetTester tester, {
    bool isEphemeral = false,
  }) async {
    tester.view.physicalSize = const Size(1200, 3000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: MallowTheme.lightTheme,
        home: CurationScreen(
          group: group,
          ownerAddress: 'wallet-owner',
          isEphemeral: isEphemeral,
          preloadedArtworks: const [],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  Future<void> openSheet(WidgetTester tester) async {
    final kebab = find.byWidgetPredicate(
      (w) =>
          w is SvgPicture &&
          w.bytesLoader is SvgAssetLoader &&
          (w.bytesLoader as SvgAssetLoader).assetName.contains('dots_vertical'),
    );
    await tester.tap(
      find.ancestor(of: kebab, matching: find.byType(GestureDetector)).first,
    );
    await tester.pumpAndSettle();
    // A sheet swallows taps for a moment after it opens.
    await tester.pump(MallowTheme.sheetTapGuardMinimum * 2);
  }

  Future<void> closeSheet(WidgetTester tester) async {
    tester.firstState<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();
  }

  Finder count(Pattern text) => find.textContaining(text, findRichText: true);

  testWidgets('shows the count and likes on the server, at once', (
    tester,
  ) async {
    when(
      () => repo.getLikes(id),
    ).thenAnswer((_) async => state(2, isLiked: false));
    final answer = Completer<api.CurationLikes>();
    when(() => repo.like(id)).thenAnswer((_) => answer.future);

    await pumpScreen(tester);
    expect(count('2 likes'), findsWidgets);

    await openSheet(tester);
    await tester.tap(find.text('Like curation'));
    await tester.pump();
    await tester.pump();
    // Before the answer, and a second tap waits for it.
    expect(count('3 likes'), findsWidgets);
    await tester.tap(find.text('Unlike curation'));
    await tester.pump();
    verifyNever(() => repo.unlike(id));

    // Someone else liked it meanwhile.
    answer.complete(state(4, isLiked: true));
    await tester.pump();
    await tester.pump();
    expect(count('4 likes'), findsWidgets);
    expect(find.text('Unlike curation'), findsOneWidget);
    expect(prefs.isCurationLiked(id), isFalse);
    await closeSheet(tester);
  });

  testWidgets('takes a like back, and reverts when that fails', (tester) async {
    when(
      () => repo.getLikes(id),
    ).thenAnswer((_) async => state(1, isLiked: true));
    when(() => repo.unlike(id)).thenThrow(Exception('offline'));

    await pumpScreen(tester);
    await openSheet(tester);
    await tester.tap(find.text('Unlike curation'));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(count('1 like'), findsWidgets);
    expect(find.text('Unlike curation'), findsOneWidget);
    expect(find.text('Failed to unlike'), findsOneWidget);

    when(
      () => repo.unlike(id),
    ).thenAnswer((_) async => state(0, isLiked: false));
    await tester.tap(find.text('Unlike curation'));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.text('Like curation'), findsOneWidget);
    expect(count(RegExp(r'\d likes?')), findsNothing);
    await closeSheet(tester);
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('never sends a like an older build kept on the device: the '
      'device does not know whose it was', (tester) async {
    await prefs.setCurationLiked(id, true);
    when(
      () => repo.getLikes(id),
    ).thenAnswer((_) async => state(2, isLiked: false));

    await pumpScreen(tester);
    await tester.pump();
    verifyNever(() => repo.like(any(), background: any(named: 'background')));
    // The count is the server's, and the heart is as that build left it.
    expect(count('2 likes'), findsWidgets);
    expect(prefs.isCurationLiked(id), isTrue);
    await openSheet(tester);
    expect(find.text('Unlike curation'), findsOneWidget);
    await closeSheet(tester);
  });

  testWidgets('a tap is what sends it, as the profile that tapped', (
    tester,
  ) async {
    await prefs.setCurationLiked(id, true);
    when(
      () => repo.getLikes(id),
    ).thenAnswer((_) async => state(0, isLiked: false));
    when(
      () => repo.unlike(id),
    ).thenAnswer((_) async => state(0, isLiked: false));
    when(() => repo.like(id)).thenAnswer((_) async => state(1, isLiked: true));

    await pumpScreen(tester);
    await openSheet(tester);
    // The first tap takes the device's own note back.
    await tester.tap(find.text('Unlike curation'));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(prefs.isCurationLiked(id), isFalse);
    expect(find.text('Like curation'), findsOneWidget);
    await tester.tap(find.text('Like curation'));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    verify(() => repo.like(id)).called(1);
    expect(count('1 like'), findsWidgets);
    await closeSheet(tester);
  });

  testWidgets('the device forgets its note once the server has the like', (
    tester,
  ) async {
    await prefs.setCurationLiked(id, true);
    when(
      () => repo.getLikes(id),
    ).thenAnswer((_) async => state(3, isLiked: true));

    await pumpScreen(tester);
    await tester.pump();
    expect(count('3 likes'), findsWidgets);
    expect(prefs.isCurationLiked(id), isFalse);
    verifyNever(() => repo.like(any(), background: any(named: 'background')));
  });

  testWidgets('a refresh during a tap does not bring back the heart from '
      'before it', (tester) async {
    when(
      () => repo.getLikes(id),
    ).thenAnswer((_) async => state(2, isLiked: false));
    final liked = Completer<api.CurationLikes>();
    when(() => repo.like(id)).thenAnswer((_) => liked.future);

    await pumpScreen(tester);
    await openSheet(tester);
    await tester.tap(find.text('Like curation'));
    await tester.pump();
    await tester.pump();
    expect(find.text('Unlike curation'), findsOneWidget);

    // A pull to refresh while the like is on the wire, answered with what
    // the server had before it, and only after the like itself.
    final stale = Completer<api.CurationLikes>();
    when(() => repo.getLikes(id)).thenAnswer((_) => stale.future);
    unawaited(
      tester
          .widget<MallowRefreshIndicator>(find.byType(MallowRefreshIndicator))
          .onRefresh(),
    );
    await tester.pump();
    liked.complete(state(3, isLiked: true));
    await tester.pump();
    await tester.pump();
    stale.complete(state(2, isLiked: false));
    await tester.pump();
    await tester.pump();

    expect(find.text('Unlike curation'), findsOneWidget);
    expect(count('3 likes'), findsWidgets);
    await closeSheet(tester);
  });

  testWidgets('an ephemeral curation has no likes to read', (tester) async {
    await pumpScreen(tester, isEphemeral: true);
    verifyNever(() => repo.getLikes(any()));
  });
}
