import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/core/models/account.dart';
import 'package:mallow_wallet/core/services/seed_vault_service.dart';
import 'package:mallow_wallet/core/services/wallet_repository.dart';
import 'package:mallow_wallet/di.dart';
import 'package:mallow_wallet/features/accounts/screens/add_account_screen.dart';
import 'package:mallow_wallet/features/accounts/screens/add_wallet_screen.dart';
import 'package:mallow_wallet/features/onboarding/widgets/import_wallet_menu.dart';
import 'package:mallow_wallet/shared/theme/mallow_theme.dart';
import 'package:mocktail/mocktail.dart';

class _MockSeedVault extends Mock implements SeedVaultService {}

class _MockRepo extends Mock implements WalletRepository {}

/// One binary ships to both stores, and Seed Vault is gated at runtime rather
/// than behind a build flavour. Every entry point therefore has to be invisible
/// on a device without a Seed Vault implementation — otherwise a normal Android
/// phone shows an import row that can only dead-end, and iOS shows an Android
/// feature.
void main() {
  late _MockSeedVault seedVault;
  late _MockRepo repo;

  setUp(() {
    seedVault = _MockSeedVault();
    repo = _MockRepo();
    for (final t in [
      () => sl.registerSingleton<SeedVaultService>(seedVault),
      () => sl.registerSingleton<WalletRepository>(repo),
    ]) {
      t();
    }
    when(repo.getAccountViews).thenAnswer((_) async => const <Account>[]);
  });

  tearDown(() {
    sl.unregister<SeedVaultService>();
    sl.unregister<WalletRepository>();
  });

  Future<void> pump(WidgetTester tester, Widget child) async {
    tester.view.physicalSize = const Size(500, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      MaterialApp(theme: MallowTheme.lightTheme, home: child),
    );
    await tester.pumpAndSettle();
  }

  group('Add account', () {
    testWidgets('hides the Seed Vault row on a device without one', (
      tester,
    ) async {
      when(seedVault.isAvailable).thenAnswer((_) async => false);

      await pump(tester, const AddAccountScreen());

      expect(find.text('Import from Seed Vault'), findsNothing);
      // The rest of the menu is untouched.
      expect(find.text('Connect hardware wallet'), findsOneWidget);
    });

    testWidgets('shows it on a device that has one', (tester) async {
      when(seedVault.isAvailable).thenAnswer((_) async => true);

      await pump(tester, const AddAccountScreen());

      expect(find.text('Import from Seed Vault'), findsOneWidget);
    });
  });

  group('Add wallet', () {
    testWidgets('hides the Seed Vault row on a device without one', (
      tester,
    ) async {
      when(seedVault.isAvailable).thenAnswer((_) async => false);

      await pump(tester, const AddWalletScreen(accountId: 'acct-1'));

      expect(find.text('Import from Seed Vault'), findsNothing);
      expect(find.text('Connect hardware wallet'), findsOneWidget);
    });

    testWidgets('shows it on a device that has one', (tester) async {
      when(seedVault.isAvailable).thenAnswer((_) async => true);

      await pump(tester, const AddWalletScreen(accountId: 'acct-1'));

      expect(find.text('Import from Seed Vault'), findsOneWidget);
    });
  });

  group('Welcome ("I already have a wallet")', () {
    // The sheet itself carries no Seed Vault button any more: it offers the
    // recovery phrase and "More options", and the list behind "More options"
    // is the Add account screen in its onboarding form, which gates the row
    // the same way.
    testWidgets('the sheet has no Seed Vault button of its own', (
      tester,
    ) async {
      when(seedVault.isAvailable).thenAnswer((_) async => true);

      await pump(
        tester,
        ImportWalletMenu(
          onGoogleSignIn: () async => null,
          onAppleSignIn: () async => null,
          onRecoveryPhraseTap: () {},
          onMoreOptionsTap: () {},
        ),
      );

      expect(find.text('Use Seed Vault'), findsNothing);
      expect(find.text('More options'), findsOneWidget);
    });

    testWidgets('"More options" hides the Seed Vault row on a device without '
        'one', (tester) async {
      when(seedVault.isAvailable).thenAnswer((_) async => false);

      await pump(tester, const AddAccountScreen(isOnboarding: true));

      expect(find.text('Import from Seed Vault'), findsNothing);
      expect(find.text('Connect hardware wallet'), findsOneWidget);
    });

    testWidgets('"More options" shows it on a device that has one', (
      tester,
    ) async {
      when(seedVault.isAvailable).thenAnswer((_) async => true);

      await pump(tester, const AddAccountScreen(isOnboarding: true));

      expect(find.text('Import from Seed Vault'), findsOneWidget);
    });
  });
}
