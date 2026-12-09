part of '../account_menu_drawer.dart';

class _BottomSection extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        MenuRow(
          icon: 'assets/icons/help.svg',
          label: 'Get help',
          onTap: () => _launchUrl(AccountMenuLinks.discord),
        ),
        const SizedBox(height: 8),
        MenuRow(
          icon: 'assets/icons/star.svg',
          label: 'Review',
          onTap: () => _openReviewPage(context),
        ),
        const SizedBox(height: 20),
        Divider(height: 1, color: context.mallowColors.dividerLight),
        const SizedBox(height: 20),
        Row(
          children: [
            _SocialIcon(
              icon: 'assets/icons/brand_x.svg',
              onTap: () => _launchUrl(AccountMenuLinks.twitter),
              padding: 4,
            ),
            const SizedBox(width: 4),
            _SocialIcon(
              icon: 'assets/icons/brand_ig.svg',
              onTap: () => _launchUrl(AccountMenuLinks.instagram),
              padding: 4,
            ),
            const SizedBox(width: 4),
            _SocialIcon(
              icon: 'assets/icons/docs.svg',
              onTap: () => _launchUrl(AccountMenuLinks.docs),
            ),
            const SizedBox(width: 4),
            _SocialIcon(
              icon: 'assets/icons/github.svg',
              onTap: () => _launchUrl(AccountMenuLinks.github),
            ),
            const SizedBox(width: 4),
            _SocialIcon(
              icon: 'assets/icons/mallow_icon.svg',
              onTap: () => _launchUrl(AccountMenuLinks.mallow),
              padding: 6,
            ),
          ],
        ),
      ],
    );
  }

  /// Opens the store's review page. Not the native rating prompt: the OS
  /// rations that and declines without saying so, which on iOS left this row
  /// doing nothing. See [AppReviewService].
  Future<void> _openReviewPage(BuildContext context) async {
    final opened = await sl<AppReviewService>().openReviewPage();
    if (opened || !context.mounted) return;
    AppSnackBar.show(
      context,
      "Couldn't open the store",
      type: AppSnackBarType.error,
    );
  }

  Future<void> _launchUrl(String url) async {
    final uri = Uri.parse(url);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.inAppBrowserView);
    }
  }
}
