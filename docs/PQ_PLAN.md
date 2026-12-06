# Erebrus Quantum: Drop work order (`feat/pq-plan`)

Repo: the repository that holds the Erebrus Drop client (desktop and mobile transfer, pairing, storage access). Save this file as `docs/PQ_PLAN.md`.
Companion work orders on the same branch name: `erebrus` (node), `erebrus-gateway`, `erebrus-vpn`, the AI repo.

## Goal

A file can be sealed to paired devices with hybrid post-quantum encryption and then moved over any existing Drop path: direct LAN transfer, WebDAV, node storage, or a tunnel. The seal travels with the file, so it works offline and without TLS. Existing transfer, discovery and storage code is unchanged.

## Decisions (not open for redesign)

1. **age hybrid, as shipped.** Use `filippo.io/age` v1.3+ native hybrid recipients (ML-KEM-768 + X25519) and its streaming format. No custom envelope, no HPKE layer, no second cipher on top, no pure-Dart cryptography.
2. **Recipients are paired devices only, in v1.** A device's recipient key is exchanged during the existing pairing flow and confirmed by the user. There is no gateway key directory, no revocation list and no workspace-wide sharing in this branch.
3. **The seal is independent of transport.** A sealed file sent over plain LAN HTTP is `hybrid_sealed`. An unsealed file sent over a PQ tunnel is not.
4. **No recovery in v1.** A lost device key means files sealed only to it are unreadable. The UI says so before the first sealed send. No escrow.
5. **One native bridge.** Use the same native library the VPN client uses for `SealPSK`. Go is preferred because the age reference implementation is Go.
6. **Storage sees ciphertext.** Node storage (Kubo) and WebDAV receive opaque bytes. Nothing changes on the node.

## Step 0. Inventory (read-only; write `docs/PQ_INVENTORY.md`, then stop and report)

1. Where Drop lives, and the native bridge available to it. If Drop is not in the same build as the VPN client, report how the `SealPSK` bridge module can be shared before starting D1.
2. The pairing flow: what is exchanged, where paired devices are stored, what the user confirms.
3. Current file encryption, if any, and the on-disk or on-wire format, so legacy files can be labelled and read.
4. The send and receive pipeline: where bytes are read from and written to disk, whether it streams, how resume and cancel work.
5. Where the file name and size travel, and who can see them on each path.
6. How uploads to node storage are authorised through the gateway.

## Shared contract (identical in all five work orders)

Keys, signatures and sealed blobs are standard base64 with padding unless stated. WireGuard keys use the same encoding as a WireGuard config file.

**C1. Node PQ capability.** Sent as `capabilities.pq` in the node `hello`, served unchanged in the gateway's node record, and shown in node `/api/v2/status`:

```json
"pq": {
  "v": 1,
  "psk_recipient": "age1pq1...",
  "psk_recipient_sig": "<Ed25519 signature>",
  "api_tls_spki_sha256": "<lowercase hex>"
}
```

- The signature is plain Ed25519 by the node's libp2p identity key (the key embedded in `node_id`) over the UTF-8 bytes of `"erebrus-pq-v1\n" + node_id + "\n" + node_wg_public_key + "\n" + psk_recipient`.
- A node is **PQ-capable** when `psk_recipient` is present and `psk_recipient_sig` verifies. The gateway and the client each verify it.
- `api_tls_spki_sha256` is the SHA-256 of the node API certificate's SubjectPublicKeyInfo. It is independent of PQ capability and may appear without the recipient fields.

**C2. Sealed PSK.** One additive field in the existing peer upsert body, relayed unchanged client → gateway → node:

```json
"wg_psk_sealed": "<an age v1 binary file encrypted to psk_recipient only>"
```

The plaintext inside the age file is exactly this JSON:

```json
{"v":1,"psk":"<32 bytes>","client_wg_public_key":"...","node_wg_public_key":"...","node_id":"...","exp":1765584000}
```

- The client generates `psk` from the OS CSPRNG, one per upsert, and sets `exp` to now + 5 minutes (Unix seconds). The node accepts an `exp` that is in the future and at most 10 minutes ahead.
- `wg_psk_sealed` and `wg_preshared_key` are mutually exclusive. `wg_preshared_key` keeps its current behaviour.
- The gateway forwards `wg_psk_sealed` only to a PQ-capable node. Otherwise it returns `PQ_UNAVAILABLE`.
- The node rejects any mismatch or expiry. For a sealed peer it never returns the PSK, and the bundle carries `wireguard.psk_mode: "sealed"`. The field is absent for other peers.
- A completed WireGuard handshake is the confirmation that both ends hold the PSK.
- The node reports its count of sealed peers as `load.wg_peers_pq` in `heartbeat`.

**C3. Workspace policy** (gateway → clients):

```json
{"policy_version":1,"quantum_mode":"preferred","require_sealed_drop":false,"allow_local_plaintext":true}
```

- `quantum_mode` is `preferred` (default) or `required`.
- Under `required`: VPN peers must use a sealed PSK; new Drop sends and uploads must be `hybrid_sealed`; remote AI requests go only over a `pq_tunnel` path. Anything else is blocked, never downgraded.
- `require_sealed_drop` applies the Drop rule on its own, in either mode.
- `allow_local_plaintext` governs unsealed content to an explicitly paired device on the local network: AI requests, and Drop sends that are not sealed. Loopback is always allowed. When false, those are blocked with `LOCAL_PLAINTEXT_DISABLED`.
- A client that cannot refresh policy keeps enforcing its cached copy and reports `POLICY_STALE`. Stale never means weaker.

**C4. Labels.** The only strings used in UIs, logs and exports:

- VPN: `pq_psk`, `classical`, `blocked`
- Drop object: `hybrid_sealed`, `legacy_encrypted`, `plaintext`. Drop uploads declare one of these as `object_protection`.
- Path: `pq_tunnel`, `tunnel` (classical WireGuard), `public_tls`, `local_plaintext`, `blocked`

**C5. Reason codes.**

- `PQ_UNAVAILABLE`: a PQ-protected path is required or requested, and the node, tunnel or platform cannot provide it.
- `SEALED_REQUIRED`: policy requires a sealed PSK or a sealed Drop object, and the request is not sealed.
- `LOCAL_PLAINTEXT_DISABLED`: policy forbids unsealed content to local devices.
- `NOT_PAIRED`: the local device is not explicitly paired, or its pinned key changed.
- `INSECURE_TRANSPORT`: plain HTTP to a non-local destination, or a redirect that downgrades the scheme.
- `POLICY_STALE`: policy could not be refreshed; the cached copy is being enforced.

**C6. Claim boundary.** Key delivery is post-quantum; authentication (WireGuard keys, node identity, TLS certificates) is classical. The gateway is trusted to name the right node. `pq_tunnel` describes this device's hop to the node; the exit node and the inference host see plaintext. File names and sizes of sealed Drop objects stay visible. No FIPS claim.

**C7. Order across repos.**

1. Gateway G1, G2, G3.
2. Node N1, N2, N3.
3. VPN V1, V2. Drop D1 to D3 can start once the V1 bridge exists.
4. Gateway G4, then VPN V3, AI A1 to A3, Drop D4.
5. Gateway G5, node N4, VPN V4.

## Work, in order

### D1. Bridge functions

Add to the existing native library, next to `SealPSK`:

```
GenerateIdentity() -> (identitySecret, recipient)
EncryptFile(inPath, outPath, recipients[]) -> error      // streaming, cancellable
DecryptFile(inPath, outPath, identitySecret) -> error    // streaming, cancellable
Fingerprint(recipient) -> string                         // short form for user comparison
```

- Thin wrappers over `age.GenerateHybridIdentity`, `age.ParseHybridRecipient`, `age.Encrypt` and `age.Decrypt` (names as exported by age v1.3.2; re-check against the version you pin). Recipients start with `age1pq1`.
- Accept hybrid recipients only. age refuses to mix hybrid and classical recipients in one file; keep that behaviour and test it.
- Stream between file paths or descriptors. Never hold a whole file in memory. Secrets do not appear in errors or logs.
- `DecryptFile` writes to a temporary file in a private directory and renames it into place only after the full stream has authenticated. On error or cancel it deletes the partial output.
- Commit a small set of test vectors (identity, recipient, ciphertext, plaintext hash) generated by the upstream `age` CLI.

Accept: each platform decrypts the committed vectors and vectors produced by every other platform; a truncated or bit-flipped file fails and leaves no output; a 5 GB file completes with flat memory.

### D2. Device identity and pairing

- Generate one hybrid identity per device on first use. Store the secret in OS secure storage (Keychain, Keystore-wrapped, or the desktop equivalent). It never leaves the device and is excluded from backups and exports.
- Extend the existing pairing exchange with the device's recipient string. Show `Fingerprint(recipient)` on both devices and require the user to confirm they match before the device becomes a sealed-share recipient.
- Store the pinned recipient with the paired device. If a paired device later presents a different recipient, stop, mark it `NOT_PAIRED` for sealed sharing, and require pairing again.

Accept: two devices paired offline can exchange recipients; a swapped recipient is detected and blocks sealed sends.

### D3. Sealed send and receive

- Send: `EncryptFile` to the selected paired devices plus the sender's own recipient, then hand the ciphertext to the existing transfer or upload path unchanged. Set `object_protection` (C4) to `hybrid_sealed` in the existing transfer metadata.
- Receive: when `object_protection` is `hybrid_sealed` or the payload starts with the age header, `DecryptFile`, then run the existing post-receive steps on the plaintext, including file-name sanitising.
- Label every object with a C4 object label. Files in the current format are `legacy_encrypted` or `plaintext` and stay readable. No silent re-encryption. Offer "seal a copy" as an explicit local action.
- File name and size remain visible wherever they are visible today. Record that in the UI help text and do not claim otherwise.
- For node storage, upload ciphertext and send `object_protection` in the existing upload request so the gateway can enforce policy and count objects.

Accept: sealed share between paired devices works with Wi-Fi only and no internet; node storage and WebDAV contain only ciphertext for sealed objects; an unpaired device cannot decrypt; legacy files still open; resume and cancel behave as before.

### D4. Policy

- When `require_sealed_drop` is true, or `quantum_mode` is `required`, new sends and uploads must be sealed. An unsealed attempt returns `SEALED_REQUIRED` before any bytes are sent. Receiving and reading existing objects is not blocked.
- When `allow_local_plaintext` is false, an unsealed send to a local device returns `LOCAL_PLAINTEXT_DISABLED`. Sealed sends are unaffected.
- Sends go only to paired devices; anything else returns `NOT_PAIRED`, as in D2.
- If policy cannot be refreshed, keep enforcing the cached copy and report `POLICY_STALE`.

Accept: with the sealed rule on, unsealed sends are blocked on every path including LAN; with `allow_local_plaintext` false, only sealed sends reach local devices; with default policy, existing behaviour is unchanged.

### Release gate

Independent security review of D1 to D3 before sealed Drop is enabled for production customers. Until then it ships behind a per-workspace flag.

## Out of scope

A device key directory on the gateway, revocation, group or workspace-wide recipients, key recovery or escrow, sender signatures, hiding file names or sizes, server-side previews of sealed files, changes to discovery or transfer protocols, TLS for LAN transfers.

## Report back per PR

Files changed, test commands and output per platform, large-file memory and throughput against the pre-change baseline, unresolved risks. Stop and ask before changing the shared contract.
