import 'package:flutter/material.dart';

import '../../../../shared/theme/mallow_theme.dart';
import '../../../../shared/widgets/mallow_button.dart';
import '../../services/artwork_bloc.dart';
import 'artwork_sheet_frame.dart';

/// Bottom sheet shown when the connected wallet is the seller of an artwork
/// listed on Tensor's marketplace.
///
/// While listed the asset sits in Tensor's escrow, not in the seller's wallet.
/// Cancelling returns it, which is the only way the seller gets it back
/// without a sale, so the cancel is always offered, store builds included.
/// The price is changed on Tensor itself.
///
/// Triggered by `owner` × `buyNow` × Tensor in `resolveArtworkActionState`.
class ArtworkTensorOwnerSheet extends StatelessWidget {
  const ArtworkTensorOwnerSheet({
    required this.artwork,
    required this.onCancelListing,
    this.isLoading = false,
    super.key,
  });

  final ArtworkDetails artwork;

  /// Builds and signs Tensor's own cancel for this asset.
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
                'Listed on Tensor',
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
        ],
      ),
    );
  }
}
