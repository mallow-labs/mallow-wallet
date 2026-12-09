# Signing links

How another app on the same device asks mallow wallet to connect and to sign. Your app opens a link; the wallet shows its connect or review sheet; the wallet opens your `redirect_link` with the answer.

The methods, parameters and encryption are the ones Solana wallets already share for deep links. If your app speaks them to another wallet, change the base link and read the wallet's key from `mallow_encryption_public_key`. Solana only.

The wallet's side of this, and what it does and does not trust, is in [security.md](security.md) under *Requests from other apps (signing links)*.

## Links

| Form | Link |
|---|---|
| Custom scheme | `mallowwallet://v1/<method>?<parameters>` |
| Verified link | `https://mallow.art/ul/v1/<method>?<parameters>` |

Both carry the same request. The custom scheme works wherever the wallet is installed. The verified form is delivered only to the wallet, by the operating system. If it opens the website instead, the wallet is not installed, or is a version from before signing links. The page there offers to open the wallet by the custom scheme, with the same request, and links to the stores. On iOS, a version of the wallet from before signing links takes the verified link and does nothing with it, so give the user a way to try again with the custom scheme.

Methods: `connect`, `disconnect`, `signMessage`, `signTransaction`, `signAllTransactions`, `signAndSendTransaction`. Names are case-sensitive.

Every parameter may appear once. Bytes are base58 throughout.

## Connect

```
mallowwallet://v1/connect
  ?app_url=https%3A%2F%2Fapp.example.org
  &dapp_encryption_public_key=<base58, 32 bytes>
  &redirect_link=exampleapp%3A%2F%2Fwallet%2Fconnected
  &cluster=mainnet-beta
```

| Parameter | Required | |
|---|---|---|
| `app_url` | yes | An HTTPS address of your app. The wallet shows its origin as your app's name, and says that it cannot verify it. |
| `dapp_encryption_public_key` | yes | An X25519 public key your app made for this connection. Keep the secret half. |
| `redirect_link` | yes | Where the answer goes. See [Redirects](#redirects). |
| `cluster` | no | `mainnet-beta` (the default). `devnet` only in a development build of the wallet. |

Approved, the wallet opens:

```
<redirect_link>?mallow_encryption_public_key=<base58>&nonce=<base58>&data=<base58>
```

`data` decrypts (see [Encryption](#encryption)) to:

```json
{ "public_key": "<the wallet's address>", "session": "<token>" }
```

Keep `mallow_encryption_public_key` and `session`. Every later request needs both. The connection lasts until your app, or the user, ends it. The wallet signs with the address it gave you, whichever wallet the user has active later.

Connecting again with the same `dapp_encryption_public_key` replaces the earlier connection.

## Requests

Every method but `connect` takes the same four parameters:

| Parameter | |
|---|---|
| `dapp_encryption_public_key` | The key you connected with. |
| `nonce` | 24 random bytes, new for every request. |
| `redirect_link` | Where the answer goes. It must be under the same scheme (or the same HTTPS origin) as the one you connected with. |
| `payload` | The JSON below, encrypted with `nonce`. |

A successful answer is `<redirect_link>?nonce=<base58>&data=<base58>`, where `data` decrypts to the result.

| Method | Payload | Result |
|---|---|---|
| `signMessage` | `{ "session", "message": "<base58>" }` | `{ "signature": "<base58>" }` |
| `signTransaction` | `{ "session", "transaction": "<base58>" }` | `{ "transaction": "<base58, signed>" }` |
| `signAllTransactions` | `{ "session", "transactions": ["<base58>", …] }` | `{ "transactions": ["<base58, signed>", …] }` |
| `signAndSendTransaction` | `{ "session", "transaction": "<base58>", "sendOptions": { … } }` | `{ "signature": "<base58>" }` |
| `disconnect` | `{ "session" }` | none: the wallet opens `redirect_link` as it is |

- A transaction is a serialized legacy or versioned transaction, at most 1232 bytes.
- `signAllTransactions` takes 1 to 100 transactions, as far as the payload limit below allows, reviewed and approved as one.
- `sendOptions` may set `skipPreflight`, `preflightCommitment`, `commitment`, `minContextSlot`, and `maxRetries` (zero only). Other keys are ignored.
- `signMessage` signs the bytes as given. A `display` field is accepted and ignored: the wallet decides how to show the message. A message that could be read as a transaction is refused, and a Ledger wallet cannot sign a message this way.
- The encrypted `payload` may be at most 64,000 base58 characters, about 46 kB before encoding.

## Errors

A refusal comes back in the clear:

```
<redirect_link>?errorCode=4001&errorMessage=User%20rejected%20the%20request.
```

| Code | Meaning |
|---|---|
| `4001` | The user rejected the request, or it was cancelled or timed out (three minutes). |
| `4100` | The session token is wrong, the connected wallet is gone, or requests are switched off. |
| `4200` | The connected wallet cannot do this (a view-only wallet, a message on a Ledger). |
| `-32602` | The payload is malformed. |
| `-32603` | The wallet failed. |

**Some links get no answer at all.** The wallet reports these on its own screen and opens nothing, so that no one can use it to launch a link of their choosing:

- a link it cannot read, or a `connect` it refuses before showing a sheet (no HTTPS `app_url`, an unsupported `cluster`, no Solana wallet);
- a request from a key that is not connected, or whose payload does not decrypt with that connection's keys;
- a request whose `redirect_link` is under a different scheme or origin than the connection's;
- a request delivered twice: the second is dropped;
- a request the user could not answer within five minutes of its arrival because the wallet stayed locked.

A locked wallet is not a rejection. The user is asked to unlock first and then sees the request, and a request the lock interrupts is shown again after the unlock.

Give the user a way to try again rather than waiting for an answer indefinitely.

## Redirects

`redirect_link` is your app's own scheme (`exampleapp://…`) or an HTTPS link. Not `http`, and not a scheme that belongs to the system (`tel:`, `sms:`, `mailto:`, `intent:`, `file:`, store links and the like). At most 2048 characters. The wallet adds its parameters to whatever query the link already has.

## Encryption

NaCl `box`: X25519 key agreement, then XSalsa20-Poly1305. The shared secret comes from your secret key and `mallow_encryption_public_key`; the wallet uses its own secret key and your `dapp_encryption_public_key`. Each side picks a fresh 24-byte nonce for each message it encrypts.

With `tweetnacl` and `bs58`:

```ts
import nacl from 'tweetnacl';
import bs58 from 'bs58';

const keys = nacl.box.keyPair(); // once per connection; keep keys.secretKey

// 1. Connect.
const connect = new URL('mallowwallet://v1/connect');
connect.searchParams.set('app_url', 'https://app.example.org');
connect.searchParams.set('dapp_encryption_public_key', bs58.encode(keys.publicKey));
connect.searchParams.set('redirect_link', 'exampleapp://wallet/connected');
// open connect.toString()

// 2. Read the answer your redirect receives.
function read(answer: URL, walletKey: Uint8Array) {
  const error = answer.searchParams.get('errorCode');
  if (error) throw new Error(`${error}: ${answer.searchParams.get('errorMessage')}`);
  const plain = nacl.box.open(
    bs58.decode(answer.searchParams.get('data')!),
    bs58.decode(answer.searchParams.get('nonce')!),
    walletKey,
    keys.secretKey,
  );
  if (!plain) throw new Error('Not from the wallet');
  return JSON.parse(new TextDecoder().decode(plain));
}
// const walletKey = bs58.decode(answer.searchParams.get('mallow_encryption_public_key')!);
// const { public_key, session } = read(answer, walletKey);

// 3. Ask for a signature.
function request(method: string, payload: object, walletKey: Uint8Array) {
  const nonce = nacl.randomBytes(24);
  const sealed = nacl.box(
    new TextEncoder().encode(JSON.stringify(payload)),
    nonce,
    walletKey,
    keys.secretKey,
  );
  const link = new URL(`mallowwallet://v1/${method}`);
  link.searchParams.set('dapp_encryption_public_key', bs58.encode(keys.publicKey));
  link.searchParams.set('nonce', bs58.encode(nonce));
  link.searchParams.set('redirect_link', 'exampleapp://wallet/signed');
  link.searchParams.set('payload', bs58.encode(sealed));
  return link.toString();
}
// open request('signMessage', { session, message: bs58.encode(bytes) }, walletKey)
```

Treat an answer that does not decrypt as not from the wallet: any app can open your redirect.

## What the user sees

- **Connect:** the wallet's connect sheet, naming your `app_url`'s origin, the wallet to connect (the user can switch), and a line saying that the request came by link from another app or website and that its name is unverified.
- **Sign:** the same review a website in the wallet's browser gets, with that line again and without the padlock a website's address has. A transaction is simulated and shown as its effects; a message is shown as text.
- **Locked wallet:** the wallet's lock screen first, then the request.
- **Afterwards:** Browser settings → Connected apps lists your app, and the user can disconnect it there. Your app is not told; its next request gets no answer.
