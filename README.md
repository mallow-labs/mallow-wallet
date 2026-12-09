<p align="center">
  <img src="assets/icon/app_icon.png" alt="" width="96">
</p>

# mallow wallet

A security-first, self-custody wallet for Solana, Ethereum, and Tezos. iOS and
Android, built with Flutter. There is no web or desktop build.

[![CI](https://github.com/mallow-labs/mallow-wallet/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/mallow-labs/mallow-wallet/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Flutter: 3.44.8](docs/images/flutter-badge.svg)](CONTRIBUTING.md)

mallow wallet is live. Get it on the
[App Store](https://apps.apple.com/app/id6758995397),
[Google Play](https://play.google.com/store/apps/details?id=com.mallow.wallet.android)
or the Solana dApp Store: on a Solana Mobile device, open
`solanadappstore://details?id=art.mallow.twa`. The dApp Store has no web
listing, and GitHub does not render that link as clickable.
[SECURITY.md](SECURITY.md) lists the official builds and how to tell one from a
copy.

<p align="center">
  <img src="docs/images/gallery.webp" width="320"
       alt="A grid of collected artworks across Solana, Ethereum and Tezos">
</p>

<p align="center"><em>All your SOL/ETH/TEZ artworks in one place.</em></p>

---

## Security model

Each claim names what proves it; [docs/security.md](docs/security.md) has the full model.

### Key custody

| Wallet type | Where keys live | Who can sign | Proof |
|---|---|---|---|
| **Created or imported** | On device only — `MnemonicVault` (not `flutter_secure_storage`): iOS Keychain (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, no iCloud or backup); Android non-exportable AES-256-GCM key in AndroidKeystore, ciphertext only on disk. | This device only. No escrow, no server backup, no code path that transmits key material. | [`lib/core/security/`](lib/core/security/) |
| **Hardware** | Off the app — Ledger (BLE), Keystone (air-gapped two-way QR, SOL & ETH), or Android's Solana Mobile Seed Vault (SOL only, runtime-probed). | Always requires approval outside this app; mallow stores no key. | [docs/keystone.md](docs/keystone.md) |
| **Social sign-in** | Encrypted *social vault* on the backend (which cannot open it), unlocked by a device-held key in iCloud Keychain / Google E2E backup or a passkey. | Your Google/Apple account **plus** your device backup or passkey — neither alone is enough. | [`lib/core/social_vault/`](lib/core/social_vault/) |

<details>
<summary>Recovery trade-offs, passkey caveats, and older Web3Auth sign-in wallets</summary>

- **Social vault trade-offs:** Because the decryption key syncs via device backup or a passkey, a social wallet survives reinstalls and new devices, and someone with only your Google or Apple account cannot open it — but someone with that account *and* your device backup or passkey can. If you lose the Google or Apple account itself, only an exported recovery phrase brings the wallet back (Settings → Security & Privacy → Show secrets). On iOS 16 and 17 no passkey can be added, so the web needs one from an iOS 18 or Android device. Create or import a wallet instead if you want none of this.
- **Older sign-in wallets (legacy Web3Auth):** Before the social vault, Google and Apple sign-in ran through Web3Auth, where the Google or Apple account alone reproduces the keys. The app no longer contains Web3Auth and never moves such a wallet into a vault. Existing ones keep working from their stored keys, carry a small mark on their Google or Apple icon, and state what they are on their screens. If the phone is lost, recover on the mallow website with the older sign-in, export the keys there, and import them into the app.
- **Seed Vault detection:** The Seed Vault option only appears on Android when a runtime probe confirms the OS provides one — never by checking the device model, which any ROM can claim.

</details>

### Signing & approval gates

- **App lock is mandatory; per-transaction auth is opt-in and off by default.** The floor is the lock screen — biometric-first with a PIN fallback, on cold start and after 60 seconds backgrounded. `TransactionAuthGate` can require a second factor per transaction (Settings → Security & Privacy), but a default install does not prompt per signature.
- **EVM transfers simulate fail-closed.** Transfers run through `eth_simulateV1`, and signing is blocked unless the only asset movement is the one you requested; an unreachable simulation endpoint errors the transfer rather than proceeding unchecked (`_assertSimulation` in [`ethereum_transfer_service.dart`](lib/features/send/services/ethereum_transfer_service.dart)).
- **External requests arrive only via the in-app browser, WalletConnect, or signing links.** There is no Mobile Wallet Adapter endpoint. Websites connect per origin (or session) and per address across Solana, Ethereum, and Tezos; other apps can also send Solana signing links (`mallowwallet://v1/…`, [docs/signing-links.md](docs/signing-links.md)). All three surfaces share one serial approval lane, the same kill switches and step-up auth, native review screens with decoded simulation effects, and post-sign verification against the approved address.

<details>
<summary>Details: browser, WalletConnect, signing-link provenance, simulation fallback, and Seed Vault</summary>

- **Starting a connection:** Another app can open a page in the in-app browser (via the share sheet), hand over a WalletConnect `wc:` link (as can a QR code on another device), or send a Solana signing link (`mallowwallet://v1/…`, the format other Solana wallets take). Each way, the most it starts is a connection prompt you must approve, and every signature after it requires approval on a native review screen.
- **Origin & caller provenance:** In the in-app browser, the origin comes from the platform rather than the page. Over WalletConnect, the website names itself, so the proposal shows WalletConnect's Verify result and an unmatched domain requires a press-and-hold (WalletConnect exists only in builds with `WALLETCONNECT_PROJECT_ID` set). An app that asks by signing link names itself and nothing verifies the name, which the connect sheet says.
- **Simulation unavailability on dApp requests:** Transactions are simulated and shown as decoded effects; if the simulation service is unreachable, the review says so and the transaction can still be signed.
- **Seed Vault:** Adds no external signing surface — it is a key store the app calls into, not a service the app offers. A website reaches a Seed Vault wallet only through the in-app browser or WalletConnect, and the OS shows its own approval screen as well.

See [docs/security.md](docs/security.md#scope-first-party-flows-the-in-app-browser-walletconnect-and-signing-links) for the full breakdown.

</details>

### What this repository does not prove

- **Builds are not reproducible.** You cannot take a distributed binary and verify it was compiled from this source. This repository provides auditable source; [SECURITY.md](SECURITY.md) lists the official build channels.
- **Solana signing is not instruction-checked.** Solana flows simulate before you confirm, but simulation is advisory — a failure does not block signing. For backend-built transactions, the client decodes, refreshes the blockhash, signs, and broadcasts without inspecting instruction contents (`signSendConfirm` in [`lib/core/services/transaction_signing.dart`](lib/core/services/transaction_signing.dart)). Scope limits that risk, not client-side inspection.
- **The `debugPrint` guard is structural, not a content scan.** `debugPrint` is not stripped in release builds and reaches platform logs (logcat, OSLog). [`tool/lint/check_sensitive_debug_print.sh`](tool/lint/check_sensitive_debug_print.sh) bans bare `debugPrint` inside listed key- and auth-handling paths regardless of argument, and checks nothing outside them.

> [!IMPORTANT]
> [docs/security.md](docs/security.md) lists the remaining gaps under **Known gaps**. Found a vulnerability? See [SECURITY.md](SECURITY.md) — please do not open a public issue.

## Getting it running

Use the Flutter SDK version pinned in [CONTRIBUTING.md](CONTRIBUTING.md) —
`dart format` output differs between releases, so another version fails the
format check on files you never touched.

```bash
flutter pub get
./di.sh                  # code generation — NOT bare build_runner
cp .env.example .env     # then read it
touch .env.local
flutter test
```

**Always run `./di.sh`, never `dart run build_runner build` at the repository
root.** Nothing generated is checked in, so codegen is required. The root's mocks
reference types from `packages/`, which must build first; root-first makes
mockito fall back to `dynamic` and produces a wall of `invalid_override` errors
that look like your fault and are not.

`flutter analyze` and `flutter test` need no configuration. Three things stand
between that and a working app on a device:

1. **A backend — `API_BASE_URL`.** The one variable with no default of any kind.
   Unset, the app starts and local wallet operations work, but every API request
   is rejected with a `StateError` naming the variable. Point it at your own
   backend implementing `packages/mallow_api/openapi/openapi.yaml`, or use a
   `MALLOW_API_KEY` with the base URL issued alongside it.

2. **Firebase config.** The `google-services` Gradle plugin fails the Android
   build outright without its config file, and `Firebase.initializeApp()` throws
   on iOS. Both real files are gitignored; the shipped placeholders boot
   immediately and every value in them is obviously fake:

   ```bash
   cp test/e2e/google-services.placeholder.json      android/app/google-services.json
   cp test/e2e/GoogleService-Info.placeholder.plist  ios/Runner/GoogleService-Info.plist
   ```

3. **A Solana RPC endpoint with DAS** — the one that fails quietly.
   `RPC_PROXY_BASE_URL` defaults to Solana's public mainnet node, which has no
   DAS extensions. Without `searchAssets`, `getAsset` and `getAssetProof` the
   portfolio and every NFT list come back empty and nothing errors.

Then `./run.sh` (any `flutter run` flag passes through) — it is `flutter run`
with `.env` and `.env.local` compiled in, which a hand-written `flutter run` is
not. [docs/backend.md](docs/backend.md) has one section per external service and
exactly what breaks when it is missing.

## Build variables

Everything the app reads is a `--dart-define`, compiled in from `.env` at build
time. ⚠️ **A `--dart-define` is not a secret** — every value is recoverable from
the compiled binary.

| Variable | Controls | Required? | Where a value comes from |
|---|---|---|---|
| `API_BASE_URL` | The backend every API call resolves against. | **Required.** No default. | Your own backend implementing `packages/mallow_api/openapi/openapi.yaml` — or `https://api.mallow.art` if you hold a `MALLOW_API_KEY`. Set the two together. |
| `MALLOW_API_KEY` | Authenticates this build against a mallow-operated backend, sent as `x-api-key` to the `API_BASE_URL` hosts only. | Optional. The short path to a running app instead of writing a backend. | Create a free key at [mallow.art/settings/api-keys](https://mallow.art/settings/api-keys) for public `/v3` routes; for an elevated key covering first-party `/v2` wallet routes, ask in the mallow [Discord](https://mallow.art/discord) or email <support@mallow.art>. |
| `RPC_PROXY_BASE_URL` | Solana JSON-RPC **and DAS**. Drives the portfolio and every NFT list. | Optional, strongly recommended. The default has no DAS. | A DAS-capable provider: [Helius](https://www.helius.dev), [Triton](https://triton.one), [QuickNode](https://www.quicknode.com). |
| `GOOGLE_SERVER_CLIENT_ID`, `GOOGLE_IOS_CLIENT_ID`, `APPLE_SERVICES_ID` | Sign in with Google / Apple (the social vault). | Optional. Unset, that button reports it is not configured. | Your Google Cloud OAuth clients and Apple Services ID; your backend must accept their ID tokens. |
| `PASSKEY_RP_ID` | The domain social-vault passkeys belong to. | Optional. Unset, no passkeys are offered. | A domain you serve association files from. |
| `ENV` | Cluster, explorer, rewards-store path. | Optional. Defaults to `production`. | You choose. |

[docs/configuration.md](docs/configuration.md) documents all of them; [`.env.example`](.env.example) is the template.

## Forking

You are welcome to. Three things to know before you distribute a build:

- **You must rename and reskin.** The MIT license covers the code, not the mallow
  name, wordmark, logo, or the brand material in `assets/`. See
  [TRADEMARK.md](TRADEMARK.md).
- **A fork you distribute runs against your backend, not ours.** The contract is
  the vendored OpenAPI spec at `packages/mallow_api/openapi/openapi.yaml`,
  generated from private schemas — treat the vendored copy as the interface
  definition. See [docs/backend.md](docs/backend.md).
- **Store-delivery tooling is not in this repository.** Signing lanes and export
  options are internal; bring your own.

## Documentation

| | |
|---|---|
| [docs/configuration.md](docs/configuration.md) | Every build variable, what it controls, where a value comes from |
| [docs/backend.md](docs/backend.md) | What a fork must provide, service by service |
| [docs/security.md](docs/security.md) | Storage, signing gates, derivation paths, known gaps |
| [docs/architecture.md](docs/architecture.md) | Structure, naming, state management, the standalone packages |
| [docs/api.md](docs/api.md) | Endpoints and the `/v1` vs `/v2` split |
| [docs/workflow.md](docs/workflow.md) | CLI commands and testing |
| [docs/keystone.md](docs/keystone.md) | Keystone hardware wallets: connecting, QR signing, what is stored |
| [docs/signing-links.md](docs/signing-links.md) | Signing links: how another app asks the wallet to connect and sign |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Build steps, CI gates, DCO sign-off |
| [SECURITY.md](SECURITY.md) | Disclosure policy and how to verify a genuine build |
| [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) | Bundled third-party material and its licences |

## License

MIT — see [LICENSE](LICENSE). The name, logo, and brand assets are excluded; see
[TRADEMARK.md](TRADEMARK.md).
