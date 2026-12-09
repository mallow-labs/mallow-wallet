import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../../core/config/store_build.dart';
import '../../../../shared/theme/mallow_theme.dart';
import '../../../../shared/widgets/mallow_button.dart';
import '../../../market/services/collector_crypt_purchase.dart';
import '../../services/artwork_bloc.dart';
import 'artwork_sheet_frame.dart';

/// Bottom sheet shown when the connected wallet owns a card it has listed on
/// Collector Crypt's marketplace.
///
/// The card never left the owner's wallet: the marketplace holds a delegate
/// on it while it is listed. Cancelling removes that hold, which is how the
/// owner gets full use of the card back, so the cancel is always offered,
/// store builds included. The price is changed on Collector Crypt itself.
///
/// Triggered by `owner` × `buyNow` × Collector Crypt in
/// `resolveArtworkActionState`.
class ArtworkCollectorCryptOwnerSheet extends StatelessWidget {
  const ArtworkCollectorCryptOwnerSheet({
    required this.artwork,
    required this.onCancelListing,
    this.isLoading = false,
    super.key,
  });

  final ArtworkDetails artwork;

  /// Builds and signs the marketplace's own cancel for this card.
  final VoidCallback onCancelListing;

  final bool isLoading;

  @override
  Widget build(BuildContext context) {
    final colors = context.mallowColors;
    return ArtworkSheetFrame(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              ArtworkSheetPriceRow(
                rawAmount: artwork.price,
                currencyMint: artwork.currency,
              ),
              const Spacer(),
              Text(
                'Listed on Collector Crypt',
                style: MallowTheme.uiCaption.copyWith(
                  color: colors.textSecondary,
                ),
              ),
            ],
          ),
          const SizedBox(height: MallowTheme.spacingMd),
          MallowButton(
            label: 'Cancel listing',
            variant: MallowButtonVariant.secondary,
            onPressed: isLoading ? null : onCancelListing,
            isLoading: isLoading,
            isFullWidth: true,
          ),
          if (showNftCommerce)
            Center(
              child: MallowButton(
                label: 'View on Collector Crypt',
                variant: MallowButtonVariant.text,
                onPressed: () => launchUrl(
                  collectorCryptCardUrl(artwork.mintAccount),
                  mode: LaunchMode.externalApplication,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
