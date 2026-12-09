import 'dart:async';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../core/security/app_lock_bloc.dart';
import '../../core/security/pin_attempt_verifier.dart';
import '../theme/mallow_theme.dart';
import 'custom_number_pad.dart';
import 'mallow_svg_icon.dart';

/// Full-screen lock overlay that requires PIN or biometric to dismiss.
///
/// Shown when the app returns from background if a PIN is set.
class LockScreen extends StatefulWidget {
  const LockScreen({super.key});

  @override
  State<LockScreen> createState() => _LockScreenState();
}

class _LockScreenState extends State<LockScreen> {
  String _pin = '';
  static const _pinLength = 6;
  bool _verifying = false;
  Timer? _cooldownTimer;

  // Haptic-firing guards. The BlocConsumer listener re-runs on every locked
  // state emission, so these track the last observed attempt to ensure the
  // error buzz fires once per genuinely new rejected attempt and the unlock
  // buzz fires once per unlock transition.
  int _lastPinAttempt = 0;
  bool _didFireUnlockHaptic = false;

  @override
  void initState() {
    super.initState();
    // Attempt biometric unlock when lock screen appears
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _attemptBiometricUnlock();
    });
  }

  @override
  void dispose() {
    _cooldownTimer?.cancel();
    super.dispose();
  }

  void _startCooldownTimer(DateTime cooldownUntil) {
    _cooldownTimer?.cancel();
    if (!DateTime.now().isBefore(cooldownUntil)) {
      _cooldownTimer = null;
      return;
    }
    _cooldownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (!DateTime.now().isBefore(cooldownUntil)) {
        timer.cancel();
        _cooldownTimer = null;
      }
      setState(() {});
    });
  }

  void _attemptBiometricUnlock() {
    final bloc = context.read<AppLockBloc>();
    final state = bloc.state;

    if (state is AppLockStateLocked && state.biometricEnabled) {
      bloc.add(const AppLockEvent.unlockWithBiometric());
    }
  }

  @override
  Widget build(BuildContext context) {
    return BlocConsumer<AppLockBloc, AppLockState>(
      listener: (context, state) {
        if (state is AppLockStateUnlocked) {
          _verifying = false;
          _cooldownTimer?.cancel();
          _cooldownTimer = null;
          // Subtle success haptic paired with the lock screen dismissing.
          // Covers both PIN and biometric unlock (both emit Unlocked).
          // Guarded so it fires once per unlock transition.
          if (!_didFireUnlockHaptic) {
            _didFireUnlockHaptic = true;
            HapticFeedback.mediumImpact();
          }
        }
        // Reset PIN when there's a wrong attempt
        if (state is AppLockStateLocked && state.wrongPinAttempt) {
          setState(() {
            _pin = '';
            _verifying = false;
          });
          // Error haptic paired with the wrong-PIN visual (red dots + retry
          // message). Fire only on a genuinely new rejected attempt — every
          // refusal bumps `pinAttempt` — so re-emitted locked states (e.g. a
          // cancelled biometric prompt) don't re-buzz.
          if (state.pinAttempt != _lastPinAttempt) {
            HapticFeedback.heavyImpact();
          }
        }
        // Start cooldown timer when locked out
        if (state is AppLockStateLocked && state.cooldownUntil != null) {
          _startCooldownTimer(state.cooldownUntil!);
        }
        if (state is AppLockStateLocked) {
          if (_verifying && !state.wrongPinAttempt) {
            setState(() => _verifying = false);
          }
          _lastPinAttempt = state.pinAttempt;
          // Re-arm the unlock haptic so a later unlock (after a relock while
          // this widget is still mounted) buzzes again.
          _didFireUnlockHaptic = false;
        }
      },
      builder: (context, state) {
        final locked = state is AppLockStateLocked ? state : null;
        final hasPin = locked?.hasPin ?? false;
        final biometricEnabled = locked?.biometricEnabled ?? false;
        final biometricAttempting = locked?.biometricAttempting ?? false;

        // Default to the privacy-style blur whenever the OS biometric
        // prompt is in flight or the user has no PIN. This avoids a flash
        // of PIN UI on resume, and keeps the biometric-only unlock path
        // free of a number pad that can't accept input anyway.
        if (biometricAttempting || !hasPin) {
          return _LockBlurView(
            onBiometricRetry: biometricEnabled && !biometricAttempting
                ? _attemptBiometricUnlock
                : null,
          );
        }

        final wrongPinAttempt = locked?.wrongPinAttempt ?? false;
        final failedAttempts = locked?.failedAttempts ?? 0;
        final cooldownUntil = locked?.cooldownUntil;
        final isInCooldown =
            cooldownUntil != null && DateTime.now().isBefore(cooldownUntil);

        return Material(
          color: context.mallowColors.bgPrimary,
          child: SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(MallowTheme.spacingLg),
              child: Column(
                children: [
                  const Spacer(),
                  _buildLogo(),
                  const SizedBox(height: MallowTheme.spacingXl),
                  Text(
                    'Welcome back',
                    style: MallowTheme.editorialSection,
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: MallowTheme.spacingMd),
                  Text(
                    'Enter your PIN to unlock',
                    style: MallowTheme.uiMeta.copyWith(
                      color: context.mallowColors.textSecondary,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: MallowTheme.spacingXl),
                  _buildPinDots(wrongPinAttempt),
                  if (isInCooldown) ...[
                    const SizedBox(height: MallowTheme.spacingMd),
                    Text(
                      pinCooldownMessage(cooldownUntil),
                      style: MallowTheme.uiLabel.copyWith(
                        color: context.mallowColors.error,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    // There is no in-app PIN reset (nothing could verify it
                    // without the PIN), so once the ladder kicks in, say what
                    // the way out is: the recovery phrase.
                    //
                    // What a reinstall costs differs by platform, and the
                    // difference is the wallet itself, so the copy does too.
                    // On iOS the Keychain outlives the uninstall, so the
                    // reinstall lands on the Restore screen, whose Start fresh
                    // is gated but not PIN-locked for exactly this case. On
                    // Android nothing survives the uninstall — the app's
                    // storage and its keystore aliases go with it, there is no
                    // Restore screen to land on, and a user who reinstalls
                    // without the phrase has destroyed the only copy of the
                    // wallet that was on the device.
                    const SizedBox(height: MallowTheme.spacingSm),
                    Text(
                      defaultTargetPlatform == TargetPlatform.android
                          ? 'Forgot your PIN? Your recovery phrase is the only '
                                'way back. Reinstalling the app erases the '
                                'wallet stored on this device, so make sure '
                                'you have the phrase first.'
                          : 'Forgot your PIN? You will need your recovery '
                                'phrase: reinstall the app, choose Start '
                                'fresh, then import it.',
                      style: MallowTheme.uiMeta.copyWith(
                        color: context.mallowColors.textSecondary,
                      ),
                      textAlign: TextAlign.center,
                    ),
                  ] else if (wrongPinAttempt) ...[
                    const SizedBox(height: MallowTheme.spacingMd),
                    Text(
                      failedAttempts >= 3
                          ? 'Wrong PIN. ${5 - (failedAttempts % 5)} attempts remaining.'
                          : 'Wrong PIN. Please try again.',
                      style: MallowTheme.uiLabel.copyWith(
                        color: context.mallowColors.error,
                      ),
                    ),
                  ],
                  const SizedBox(height: MallowTheme.spacingXl),
                  IgnorePointer(
                    ignoring: isInCooldown || _verifying,
                    child: Opacity(
                      opacity: isInCooldown
                          ? 0.4
                          : _verifying
                          ? 0.7
                          : 1.0,
                      child: CustomNumberPad(
                        onNumberTap: _onNumberTap,
                        onBackspace: _onDelete,
                      ),
                    ),
                  ),
                  const SizedBox(height: MallowTheme.spacingLg),
                  if (biometricEnabled)
                    GestureDetector(
                      onTap: _attemptBiometricUnlock,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: MallowTheme.spacingLg,
                          vertical: MallowTheme.spacingMd,
                        ),
                        decoration: BoxDecoration(
                          color: context.mallowColors.accent.withValues(
                            alpha: 0.1,
                          ),
                          borderRadius: BorderRadius.circular(
                            MallowTheme.radiusFull,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            MallowSvgIcon(
                              'assets/icons/fingerprint.svg',
                              color: context.mallowColors.accent,
                            ),
                            const SizedBox(width: MallowTheme.spacingSm),
                            Text(
                              'Use biometrics',
                              style: MallowTheme.uiBody.copyWith(
                                color: context.mallowColors.accent,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  const Spacer(),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildLogo() {
    // Bare mallow mark, same treatment as the welcome and recovery screens:
    // black on light, inverted on dark so it stays legible in both themes.
    return SvgPicture.asset(
      'assets/icons/mallow_icon.svg',
      width: 41,
      colorFilter: ColorFilter.mode(
        context.mallowColors.textPrimary,
        BlendMode.srcIn,
      ),
    );
  }

  Widget _buildPinDots(bool hasError) {
    final errorColor = context.mallowColors.error;
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: List.generate(_pinLength, (index) {
        final isFilled = index < _pin.length;
        return AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          width: 16,
          height: 16,
          margin: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: isFilled
                ? (hasError ? errorColor : context.mallowColors.accent)
                : Colors.transparent,
            border: Border.all(
              color: hasError ? errorColor : context.mallowColors.accent,
              width: 2,
            ),
          ),
        );
      }),
    );
  }

  void _onNumberTap(String number) {
    if (_verifying || _pin.length >= _pinLength) return;

    setState(() => _pin += number);

    if (_pin.length == _pinLength) {
      _onPinComplete();
    }
  }

  void _onDelete() {
    if (_verifying || _pin.isEmpty) return;
    setState(() => _pin = _pin.substring(0, _pin.length - 1));
  }

  void _onPinComplete() {
    setState(() => _verifying = true);
    context.read<AppLockBloc>().add(AppLockEvent.unlockWithPin(_pin));
  }
}

/// Blurred placeholder shown while the OS biometric prompt is pending or when
/// the user has biometric-only auth (no PIN). Visually mirrors the privacy
/// blur used for app-switcher snapshots so the transition between the two is
/// seamless.
class _LockBlurView extends StatelessWidget {
  const _LockBlurView({this.onBiometricRetry});

  final VoidCallback? onBiometricRetry;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 30, sigmaY: 30),
        child: ColoredBox(
          color: context.mallowColors.bgPrimary.withValues(alpha: 0.6),
          child: SafeArea(
            child: Stack(
              children: [
                Center(
                  child: SvgPicture.asset(
                    'assets/icons/mallow_icon.svg',
                    width: 42,
                    height: 42,
                    colorFilter: ColorFilter.mode(
                      context.mallowColors.accent,
                      BlendMode.srcIn,
                    ),
                  ),
                ),
                if (onBiometricRetry != null)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: MallowTheme.spacingXl,
                    child: Center(
                      child: GestureDetector(
                        onTap: onBiometricRetry,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: MallowTheme.spacingLg,
                            vertical: MallowTheme.spacingMd,
                          ),
                          decoration: BoxDecoration(
                            color: context.mallowColors.accent.withValues(
                              alpha: 0.1,
                            ),
                            borderRadius: BorderRadius.circular(
                              MallowTheme.radiusFull,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              MallowSvgIcon(
                                'assets/icons/fingerprint.svg',
                                color: context.mallowColors.accent,
                              ),
                              const SizedBox(width: MallowTheme.spacingSm),
                              Text(
                                'Use biometrics',
                                style: MallowTheme.uiBody.copyWith(
                                  color: context.mallowColors.accent,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
