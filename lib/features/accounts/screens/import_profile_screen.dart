import 'dart:async';

import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../../core/router/app_router.dart';
import '../../../core/router/auth_state_notifier.dart';
import '../../../core/services/wallet_repository.dart';
import '../../../core/utils/address_format.dart' show truncateAddress;
import '../../../di.dart';
import '../../../shared/theme/mallow_theme.dart';
import '../../../shared/utils/chain.dart';
import '../../../shared/widgets/app_snack_bar.dart';
import '../../../shared/widgets/loading_indicator.dart';
import '../../../shared/widgets/mallow_button.dart';
import '../../../shared/widgets/mallow_header.dart';
import '../../../shared/widgets/mallow_pill_field.dart';
import '../../home/widgets/drawer_signal.dart';
import '../../send/widgets/send_sheet_widgets.dart' show RecipientAvatar;
import '../services/profile_import_service.dart';
import '../widgets/watch_import_intro.dart';

/// The explanation above the username field.
const String kImportProfileIntro =
    'Enter a mallow username to watch every wallet linked to that profile. '
    '$kViewOnlyNotice';

/// Shortest and longest input that is searched as a username. Below the floor
/// a query matches a large share of all profiles; above the ceiling it is not
/// a username.
const int kProfileSearchMinLength = 3;
const int kProfileSearchMaxLength = 32;

/// Time after the last keystroke before a suggestion search is sent.
const Duration kProfileSearchDebounce = Duration(milliseconds: 500);

/// Key of the suggestion row for [username].
Key profileSuggestionKey(String username) =>
    ValueKey('profile-suggestion-$username');

/// Screen for importing a mallow profile as watch wallets.
///
/// The user enters a username (suggestions appear as they type) and the app
/// adds one view-only wallet per address the profile links. Nothing imported
/// here can sign.
class ImportProfileScreen extends StatefulWidget {
  const ImportProfileScreen({this.service, super.key});

  /// Test seam. Resolved from the service locator when null.
  final ProfileImportService? service;

  @override
  State<ImportProfileScreen> createState() => _ImportProfileScreenState();
}

class _ImportProfileScreenState extends State<ImportProfileScreen> {
  final _controller = TextEditingController();
  final _focusNode = FocusNode();

  /// On the field, so the suggestions can be scrolled into view under it.
  final _fieldKey = GlobalKey();
  Timer? _debounce;

  /// Incremented on every keystroke and every pick; a search result whose
  /// token is stale is dropped, so a slow response for an older query cannot
  /// replace the suggestions for a newer one.
  int _sequence = 0;

  bool _isSearching = false;

  /// The suggestions for the current text, or null when none are shown.
  List<ImportableProfile>? _suggestions;

  /// The profile picked from the suggestions. Cleared by any edit, so Continue
  /// never imports a profile other than the one named in the field.
  ImportableProfile? _selected;

  bool _isLoading = false;
  String? _error;

  ProfileImportService get _service =>
      widget.service ?? sl<ProfileImportService>();

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _onInputChanged(String value) {
    _debounce?.cancel();
    _sequence++;
    final token = _sequence;

    final query = ProfileImportService.normalizeUsername(value);
    final searchable =
        query.length >= kProfileSearchMinLength &&
        query.length <= kProfileSearchMaxLength;

    setState(() {
      _error = null;
      _selected = null;
      _suggestions = null;
      _isSearching = searchable;
    });
    if (!searchable) return;

    _debounce = Timer(kProfileSearchDebounce, () async {
      final found = await _service.search(query);
      if (!mounted || token != _sequence) return;
      setState(() {
        _isSearching = false;
        _suggestions = found;
      });
      _revealSuggestions();
    });
  }

  /// Scrolls the field to the top of the visible area, so the suggestions
  /// under it are not hidden behind the keyboard and the Continue button. A
  /// no-op when everything already fits.
  void _revealSuggestions() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final fieldContext = _fieldKey.currentContext;
      if (!mounted || fieldContext == null) return;
      Scrollable.ensureVisible(
        fieldContext,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      );
    });
  }

  void _select(ImportableProfile profile) {
    _debounce?.cancel();
    _sequence++;
    final text = '@${profile.username}';
    _controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _focusNode.unfocus();
    setState(() {
      _error = null;
      _selected = profile;
      _suggestions = null;
      _isSearching = false;
    });
  }

  bool get _canContinue =>
      ProfileImportService.normalizeUsername(_controller.text).isNotEmpty &&
      !_isLoading;

  void _fail(String message) {
    if (!mounted) return;
    setState(() {
      _error = message;
      _isLoading = false;
    });
  }

  Future<void> _onContinue() async {
    final username = ProfileImportService.normalizeUsername(_controller.text);
    if (username.isEmpty || _isLoading) return;

    _debounce?.cancel();
    _sequence++;
    setState(() {
      _isLoading = true;
      _isSearching = false;
      _suggestions = null;
      _error = null;
    });

    var profile = _selected;
    if (profile == null) {
      try {
        profile = await _service.findByUsername(username);
      } on Object {
        _fail('Could not look up that username. Please try again.');
        return;
      }
      if (profile == null) {
        _fail('No mallow profile found for @$username');
        return;
      }
    }

    try {
      final result = await _service.importProfile(profile);
      if (result.added.isEmpty) {
        _fail(
          'Every wallet linked to @${profile.username} is already on this '
          'device.',
        );
        return;
      }
      await _service.activate(profile, result.added);
      if (!mounted) return;

      // As the first wallets on the device (reached from the welcome screen's
      // "More options"), the import continues into the app-lock setup like
      // every other first import.
      final authNotifier = sl<AuthStateNotifier>();
      if (!authNotifier.hasCompletedOnboarding) {
        authNotifier.onWalletCreated();
        context.go(AppRoutes.biometricSetup);
        return;
      }

      final count = result.added.length;
      final summary =
          '@${profile.username} imported as $count watch '
          '${count == 1 ? 'wallet' : 'wallets'}';
      AppSnackBar.show(
        context,
        result.backupFailed
            ? '$summary. Recovery data will be updated the next time your '
                  'wallets change.'
            : summary,
      );
      DrawerSignal.showAccountsOnNextOpen = true;
      context.go(AppRoutes.home);
    } on GraphSyncException {
      // The exception's own text carries the raw platform error, so it gets
      // fixed copy.
      _fail('Could not update recovery data. Please try again.');
    } on Object {
      // Wallets added before the failure stay; Continue adds the rest.
      _fail('Could not import this profile. Please try again.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.mallowColors;
    return Scaffold(
      backgroundColor: colors.bgPrimary,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Column(
            children: [
              const SizedBox(height: 8),
              const MallowHeader(title: 'Import mallow profile'),
              Expanded(
                child: SingleChildScrollView(
                  // Dragging the suggestions must not dismiss the keyboard
                  // the user is still typing the username with.
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.manual,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const SizedBox(height: 32),
                      WatchImportIntro(
                        icon: 'assets/icons/mallow_icon.svg',
                        text: kImportProfileIntro,
                        iconColor: colors.textPrimary,
                      ),
                      MallowPillField(
                        key: _fieldKey,
                        controller: _controller,
                        focusNode: _focusNode,
                        hintText: 'mallow username',
                        errorText: _error,
                        autocorrect: false,
                        enableSuggestions: false,
                        enabled: !_isLoading,
                        textInputAction: TextInputAction.done,
                        onChanged: _onInputChanged,
                        onSubmitted: (_) => _onContinue(),
                      ),
                      ..._buildBelowField(context),
                      const SizedBox(height: MallowTheme.spacingLg),
                    ],
                  ),
                ),
              ),
              MallowButton(
                label: _isLoading ? 'Importing...' : 'Continue',
                onPressed: _canContinue ? _onContinue : null,
                isFullWidth: true,
                enabled: _canContinue,
                isLoading: _isLoading,
              ),
              const SizedBox(height: 32),
            ],
          ),
        ),
      ),
    );
  }

  /// What sits under the field: the suggestions while the user types, or the
  /// picked profile's wallets once one is chosen.
  List<Widget> _buildBelowField(BuildContext context) {
    const gap = SizedBox(height: MallowTheme.spacingSm);
    final suggestions = _suggestions;
    if (_isSearching) return [gap, const _SuggestionsCard(child: _Loading())];
    if (suggestions != null) {
      return [
        gap,
        _SuggestionsCard(
          child: suggestions.isEmpty
              ? const _NoProfiles()
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final profile in suggestions)
                      _SuggestionRow(
                        key: profileSuggestionKey(profile.username),
                        profile: profile,
                        onTap: () => _select(profile),
                      ),
                  ],
                ),
        ),
      ];
    }
    final selected = _selected;
    if (selected != null) {
      return [
        const SizedBox(height: MallowTheme.spacingLg),
        _SelectedWallets(profile: selected),
      ];
    }
    return const [];
  }
}

/// The bordered card the suggestions render in — the same surface as the
/// recipient suggestions in the send flow.
class _SuggestionsCard extends StatelessWidget {
  const _SuggestionsCard({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colors = context.mallowColors;
    return Material(
      color: Colors.transparent,
      child: Container(
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: colors.bgSurface,
          borderRadius: BorderRadius.circular(MallowTheme.radiusPrimary),
          border: Border.all(color: colors.divider),
        ),
        padding: const EdgeInsets.symmetric(vertical: MallowTheme.spacingXs),
        child: child,
      ),
    );
  }
}

class _Loading extends StatelessWidget {
  const _Loading();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: MallowTheme.spacing12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: List.generate(
          3,
          (_) => const SizedBox(
            height: 44,
            child: Row(
              children: [
                ShimmerBox(width: 32, height: 32),
                SizedBox(width: MallowTheme.spacing12),
                Expanded(child: ShimmerBox(height: 12)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _NoProfiles extends StatelessWidget {
  const _NoProfiles();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: MallowTheme.spacing12,
        vertical: MallowTheme.spacingSm,
      ),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Text(
          'No profiles found',
          style: MallowTheme.uiCaption.copyWith(
            color: context.mallowColors.textSecondary,
          ),
        ),
      ),
    );
  }
}

class _SuggestionRow extends StatelessWidget {
  const _SuggestionRow({required this.profile, required this.onTap, super.key});

  final ImportableProfile profile;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.mallowColors;
    final count = profile.addresses.length;
    return InkWell(
      onTap: onTap,
      child: Container(
        height: 44,
        padding: const EdgeInsets.symmetric(horizontal: MallowTheme.spacing12),
        child: Row(
          children: [
            RecipientAvatar(
              size: 32,
              imageUrl: profile.imageUrl,
              seed: profile.addresses.first,
            ),
            const SizedBox(width: MallowTheme.spacing12),
            Expanded(
              child: Text(
                '@${profile.username}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: MallowTheme.uiBody.copyWith(color: colors.textPrimary),
              ),
            ),
            const SizedBox(width: MallowTheme.spacingSm),
            Text(
              count == 1 ? '1 wallet' : '$count wallets',
              style: MallowTheme.uiCaption.copyWith(
                color: colors.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The addresses a picked profile will be watched on, so the user can check
/// them before continuing.
class _SelectedWallets extends StatelessWidget {
  const _SelectedWallets({required this.profile});

  final ImportableProfile profile;

  @override
  Widget build(BuildContext context) {
    final colors = context.mallowColors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Wallets to watch',
          style: MallowTheme.uiMeta.copyWith(color: colors.textPrimary),
        ),
        for (final address in profile.addresses) ...[
          const SizedBox(height: MallowTheme.spacingSm),
          Row(
            children: [
              Expanded(
                child: Text(
                  Chain.fromAddress(address).label,
                  style: MallowTheme.uiMeta.copyWith(
                    color: colors.textSecondary,
                  ),
                ),
              ),
              Text(
                truncateAddress(address),
                style: MallowTheme.uiMetaTabular.copyWith(
                  color: colors.textSecondary,
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }
}
