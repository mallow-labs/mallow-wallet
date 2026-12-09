import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/shared/theme/mallow_theme.dart';
import 'package:mallow_wallet/shared/widgets/image_fallback_logo.dart';
import 'package:mallow_wallet/shared/widgets/mallow_network_image.dart';
import 'package:mallow_wallet/shared/widgets/mallow_svg_icon.dart';

Widget _host(Widget child, {ThemeData? theme}) => MaterialApp(
  theme: theme ?? MallowTheme.lightTheme,
  home: Scaffold(body: Center(child: child)),
);

MallowSvgIcon _logo(WidgetTester tester) =>
    tester.widget<MallowSvgIcon>(find.byType(MallowSvgIcon));

void main() {
  testWidgets('a failed image shows the mallow mark, not a broken-image icon', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(
        const MallowNetworkImage(
          imageUrl: '',
          logicalSize: 200,
          width: 200,
          height: 200,
        ),
      ),
    );

    expect(find.byType(ImageFallbackLogo), findsOneWidget);
    final logo = _logo(tester);
    expect(logo.assetPath, ImageFallbackLogo.asset);
    // A quarter of the tile, as on the webapp.
    expect(logo.width, 50);
  });

  testWidgets('the mark is capped at 80 dp on a large tile', (tester) async {
    await tester.pumpWidget(
      _host(const ImageFallbackLogo(logicalSize: 600, width: 600, height: 600)),
    );
    expect(_logo(tester).width, ImageFallbackLogo.maxLogoSize);
  });

  testWidgets('a small tile keeps the minimum size but fits inside the tile', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(const ImageFallbackLogo(logicalSize: 48, width: 48, height: 48)),
    );
    expect(_logo(tester).width, 24);

    await tester.pumpWidget(
      _host(const ImageFallbackLogo(logicalSize: 30, width: 30, height: 30)),
    );
    expect(_logo(tester).width, closeTo(18, 0.001));
  });

  testWidgets('a wide, short banner sizes the mark by its short side', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(const ImageFallbackLogo(logicalSize: 400, width: 400, height: 60)),
    );
    expect(_logo(tester).width, closeTo(36, 0.001));
  });

  testWidgets('the mark is faded more on a dark background', (tester) async {
    await tester.pumpWidget(
      _host(const ImageFallbackLogo(logicalSize: 200, width: 200, height: 200)),
    );
    expect(_logo(tester).color!.a, closeTo(0.2, 0.01));

    await tester.pumpWidget(
      _host(
        const ImageFallbackLogo(logicalSize: 200, width: 200, height: 200),
        theme: MallowTheme.darkTheme,
      ),
    );
    // MaterialApp animates between themes.
    await tester.pumpAndSettle();
    expect(_logo(tester).color!.a, closeTo(0.15, 0.01));
  });

  testWidgets('it lays out inside an IntrinsicHeight', (tester) async {
    await tester.pumpWidget(
      _host(
        const IntrinsicHeight(
          child: Row(children: [ImageFallbackLogo(logicalSize: 100)]),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
  });
}
