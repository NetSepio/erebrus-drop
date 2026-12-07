# Erebrus Quantum: Drop inventory and plan review

Step 0 of `docs/PQ_PLAN.md`, taken on branch `feat/pq-ready` from `main` at
`ab99892` (2026-12-06). Step 0 is read-only: this branch adds this file and
the plan, and stops here as the plan asks.

## Inventory

### 1. Where Drop lives, and the native bridge

- Erebrus Drop is its own Flutter app and repo, separate from Erebrus VPN.
- **No Go and no FFI in the build.** Native code is platform channels only:
  host folder (`lib/core/host_folder_bridge.dart`,
  `lib/core/desktop_host_folder.dart`), wallet (`lib/core/platform_wallet.dart`),
  downloads (`lib/core/platform_downloads.dart`) and network
  (`lib/core/platform_network.dart`).
- The `SealPSK` bridge from the VPN work order lives in
  `erebrus-vpn/native/erebruspq` (branch `feat/pq-ready`). The same Go package
  already contains the D1 functions, tested and built on age v1.3.2:
  `GenerateIdentity`, `EncryptFile`, `DecryptFile` (streaming, cancellable;
  plaintext is staged in a private directory the caller passes, such as the
  app's support directory, and moved to the destination only after full
  authentication; an empty private-directory path is refused, and a directory
  that exists and is empty is the normal staging directory), `Fingerprint`,
  `IsSealed`, and committed vectors from the upstream `age` CLI. Its streaming
  test (`TestLargeFileStreamsWithFlatMemory`, 128 MiB by default) fails if
  the heap grows by more than 16 MiB. A 32 MiB run on an M-series Mac: about
  450 MiB/s encrypt, 600 MiB/s decrypt, 2.9 MiB heap growth.

**How to share it.** Drop cannot link the VPN app's binary, so "the same
native library" has to mean the same source:

1. Depend on the Go module `github.com/NetSepio/erebrus-vpn/native/erebruspq`
   at a pinned commit (it has its own `go.mod`; a private repo needs
   `GOPRIVATE` and CI credentials), or move it to a small shared repo that
   both apps pin.
2. Android, iOS and macOS: `gomobile bind` it into Drop's own `.aar` and
   `.xcframework`, as `erebrus-vpn/scripts/build-erebruspq-apple.sh` does.
   Go 1.25 or 1.26 (age needs 1.25; Go 1.27 stamps a macOS 13 minimum).
3. Windows and Linux: gomobile does not target them. Build
   `go build -buildmode=c-shared` with a small C-ABI wrapper and call it
   through `dart:ffi`. This is new work, and the VPN app needs the same thing
   for its own Windows and Linux builds.

### 2. Pairing

**There is no paired-device concept.** Drop has rooms:

- A host starts a room (`lib/features/host/room_runtime_service.dart`,
  `lib/server/drop_server.dart`), optionally with a password.
- Guests join by scanning or pasting a Drop Link, a plain
  `http://<ip>:<port>` URL (`lib/features/join/join_room_service.dart`), or by
  picking a room found over mDNS `_erebrusdrop._tcp`
  (`lib/features/nearby/nearby_room_service.dart`), then entering the room
  password.
- Nothing about the other device is stored or confirmed. Rooms are ephemeral.

D2 says "extend the existing pairing exchange". There is none to extend.

### 3. Current file encryption

- **LAN rooms:** none. Files cross the LAN as plain HTTP.
- **Gateway storage:** download only. `DropGatewayClient._decryptAesGcm`
  (`lib/features/gateway/drop_gateway_client.dart:417`) reads AES-256-GCM
  with no header. The key is a user-supplied string (base64 or hex 32 bytes,
  otherwise SHA-256 of the text). The nonce comes from
  `encryption_metadata.iv` / `nonce`, or is derived from the file id when
  absent. The tag is appended or in `encryption_metadata.tag`. It decrypts the
  whole file in memory.
- The app never uploads encrypted objects: `uploadFile` never sets
  `encrypted`. Legacy encrypted objects come from other clients.
- Labels for D3: objects with `encrypted: true` are `legacy_encrypted`,
  others `plaintext`. An age file is recognisable by its header
  (`erebruspq.IsSealed`).

### 4. Send and receive pipeline

- LAN upload (guest to host): `JoinRoomService.uploadFile` streams
  `file.openRead()` into the request (`join_room_service.dart:189-215`).
- LAN receive: the host writes uploads with `openWrite`
  (`drop_server.dart:2567`). Guest downloads stream to a file
  (`join_room_service.dart:284`). Downloads and media streaming honour
  single-range `Range` requests (`drop_server.dart:2214`), so a download can
  resume. Uploads cannot.
- Cancel: transfers end when the client is closed; there is no cancel token
  in the transfer code.
- Gateway upload: `uploadFile` **reads the whole file into memory** to hash it
  (`drop_gateway_client.dart:124-146`), then `reserveUpload`
  (`POST /api/v2/drop/uploads`) and `uploadContent`
  (`PUT …/content`, streamed).
- WebDAV on the room server (`/dav`): `PUT`, `GET`, `MOVE`, and `PROPFIND`
  (`drop_server.dart`, `_handleWebDav`). Auth is the room Basic check. `PUT`
  streams through the same writer as other LAN uploads. There is no upload
  resume or cancel token. `PROPFIND` exposes names and sizes to a WebDAV
  client on the LAN. D3 has to cover this path too.

### 5. Where file names and sizes are visible

| Path | Who sees name and size |
|---|---|
| LAN room | Anyone in the room (`GET /api/files`, password-gated when set), anyone on the LAN path, and a WebDAV client (`PROPFIND` on `/dav`), because it is plaintext HTTP. The mDNS TXT record carries room and device names, not file names. |
| Gateway reservation | The gateway: `filename`, `content_type`, `size_bytes`, `sha256`, `visibility`, `scope`, `org_id`. |
| Node storage | The node (Kubo) stores the bytes. A `public` object is fetchable by anyone who has its CID. |

### 6. Upload authorisation

`reserveUpload`, `uploadContent` and downloads send the gateway session bearer
token (or an explicit `authorization` header) through `GatewayHttp`. The
gateway reserves a slot on the chosen node and the PUT streams the bytes
through it. Gateway G4 already stores `object_protection` on
`POST /api/v2/drop/uploads` and on the upload record. If the client omits it,
the gateway derives `legacy_encrypted` or `plaintext` from `encrypted`, which
never satisfies a sealed rule. Under `required` or `require_sealed_drop` the
reserve is refused with `SEALED_REQUIRED` before the node is contacted, and
the same check runs again before content is forwarded and again before
commit. Drop's `reserveUpload` still sends `encrypted` and never
`object_protection`, so a workspace that requires sealed Drop rejects current
uploads. The file object returned after commit does not echo
`object_protection` (the reservation view does). G5 counts those labels; it
does not define the field. D4 stays unimplemented until this app can send
`hybrid_sealed` and show `SEALED_REQUIRED`.

Public visibility has to stay plaintext. The gateway rejects `encrypted: true`
on a public upload before the sealed-policy check, and this app always
reserves `visibility: public` (`app.dart`). Sending
`object_protection: hybrid_sealed` on that reserve does not commit a
ciphertext object: a sealed upload has to be private, and the gateway record
still carries the filename and size. Under `required` or
`require_sealed_drop` there is no public-link upload.

## Risks found

1. **Public gateway uploads cannot be sealed.** This app always reserves
   `visibility: public` (`app.dart`). The gateway stores that object's
   plaintext under a CID anyone can fetch, and it rejects an encrypted public
   upload. Sealing (D3) does not repair this path: a sealed object has to be
   private, and the gateway record still shows the filename and size. Under
   `required` or `require_sealed_drop` today's public reserve is
   `SEALED_REQUIRED`, and a sealed public reserve fails earlier on the
   plaintext rule. There is no public-link upload in that mode.
2. **LAN rooms are plaintext**, password or not, and the server binds
   `0.0.0.0` (`drop_server.dart:801`).
3. **Gateway upload memory.** `uploadFile` loads the file to hash it, so a
   large file can exhaust memory before encryption even starts.
4. **Legacy decryption** is buffered in memory and accepts a passphrase
   hashed with a single SHA-256.
5. **No policy source.** Drop never calls `GET /api/v2/account/profile`, so it
   cannot see `quantum_policy` (C3) yet.

## Decisions needed before D1

1. **Bridge distribution:** depend on `erebrus-vpn/native/erebruspq` by
   commit, or move it to a shared repo. Plus the Windows and Linux FFI build.
2. **Pairing model for D2:** a new device-pairing flow, for example a
   persistent "trusted device" record created from inside a room, with both
   fingerprints shown and confirmed. This is a product decision, because rooms
   today are deliberately anonymous and ephemeral.
3. **`required` mode and anonymous rooms:** under `require_sealed_drop`, every
   room send to an unpaired guest becomes `NOT_PAIRED` or `SEALED_REQUIRED`.
   Confirm that this is the intended behaviour.
