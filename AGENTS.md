# BrickStoreKit

BrickStock's GPL-3 backends (`../BrickStock` repo, the `BrickStock` target of Brick Hub). Swift package, iOS/macOS 27, Swift 6.
Over MIT **BrickKit** (`../BrickKit`): the app layer (`Workspace`, documents, account, actions, App Intents, MCP) is BrickKit's
`BrickWorkspace` (re-exported here). Only BrickStore-derived or BrickStore-specific code stays here: its catalog database, the
affiliate price guide key, the BrickStore-token `AccountService` (incl. carts/wanted lists, demo account), and their parsers.
Never move code from here to BrickKit (see its AGENTS.md provenance rules). Entry points: `Workspace.brickStore(...)`,
`BrickLinkAccount.brickStore(demo:)` (`Account/AccountService.swift`).
Verify: `swift test`, and `xcodebuild -scheme BrickStoreKit -destination generic/platform=iOS build`. Tests reach BrickKit
internals with `@testable import BrickCore`/`BrickInventoryTools`.
This repo is public: no secrets, unscrubbed account data or personal paths in commits.

## Reference

A rewrite of the Qt app [rgriebl/brickstore](https://github.com/rgriebl/brickstore) (GPL-3), checked out read-only at
`../BrickStore` if present. Port behaviour and formats, not structure:
- Catalog DB: `src/bricklink/database.cpp` (BSDB chunks, LZMA-alone — use Apple's Compression, not lzmadec)
- `.bsx`: `BrickStoreXML.rnc`, `src/bricklink/io.cpp`, `src/common/documentio.cpp`
- Account/web: `src/bricklink/{core,store,order,cart,wantedlist,priceguide,picture}.cpp`

## Catalog (`Sources/BrickStoreKit/Catalog`)

- `BrickStoreCatalogSource` (a BrickKit `CatalogSource`) downloads `database-v12.lzma`, checks it, converts it with
  `BrickStoreDatabase` into BrickKit's catalog file (`catalog-v2.bkct`, same item/color order so indexes match) and saves
  its API keys to `brickstore-api-keys.plist`; the app only ever opens the converted `BrickLink.Catalog`. Conversion ~0.4 s
  release. `Workspace.brickStoreCatalogStore()` keeps it in `Application Support/BrickStoreKit` (old `database-v12*` files
  there are deleted after a successful update).
- `database-v12.lzma` = 64-byte SHA-512 of the *decompressed* DB + an **LZMA-alone** stream (not xz);
  Apple's `.lzma` decoder accepts it. Upstream's `HashHeaderCheckFilter` hashes the compressed bytes and
  compares with `!=`, so it never really verifies; `BrickStoreCatalogSource.decompress` checks it properly.
- QDataStream quirks (`QDataStream.swift`): `float`s are stored as 64-bit doubles; QString = byte count + UTF-16LE,
  `0xffffffff` = null; QColor = int8 spec + five uint16; chunks are padded to 16 bytes and repeat their header as a trailer.
- Real-DB tests download once to `~/Library/Caches/BrickStoreKitTests` and convert next to it (`BRICKSTORE_DATABASE`
  overrides the database path). Debug builds are ~50× slower.

## Inventories, pictures, price guides

- Live in BrickKit (see its AGENTS.md); their real-catalog tests stay here. Price guides come from
  `AffiliatePriceGuideProvider` (`api.bricklink.com/api/affiliate/v1/price_guide_batch`, key from the database), batched
  ≤500 per request (BrickKit batches by load: a lone request is sent at once). API naming trap: `total_quantity` = lots, `unit_quantity` = items.
- `.bsx` and BrickLink XML writers match `QXmlStreamWriter` byte for byte; fixtures in `Tests/.../Fixtures` come from the
  desktop app (see its README). Upstream `textimport.cpp` is the catalog DB builder, not a user import — not ported.
- `BRICKSTORE_LIVE_TESTS=1 swift test --filter LiveTests` hits BrickLink for real.

## Account (`Sources/BrickStoreKit/Account`)

- Auth is not a web login: the user pastes a BrickStore *access token* (171 base64url chars, from
  `WebPage.accessManagement`), exchanged at `account.prod.member.bricklink.info/.../verify-and-create-session` for a session
  token sent as `x-bl-session-token` (+ BrickStore's `x-bl-tpa-client-id`). `AccountClient` (actor) disables redirects to spot
  302→`auth/sign-in?`/401, re-signs in once and retries. Token in `KeychainCredentialStore` (iCloud-synced, local fallback).
- `BrickLink.AccountClient` conforms to BrickWorkspace's `AccountService` (`AccountService.swift`); credential = the raw token,
  kept under Keychain account `access-token`, data in `Application Support/BrickStoreKit` and `Caches/BrickStoreKit` (unchanged
  paths). Orders keep their XML in `Order.payload` to build lots on demand. The demo token "demo" answers from `DemoAccount.swift`.
  Uploads, working copies, store sync, fulfillment and pick progress live in BrickWorkspace.
- Fixtures in `Fixtures/Account` are recorded + scrubbed, with marked synthetic parts (see its README; it lists real-data quirks).
  Live: `BRICKLINK_ACCESS_TOKEN=… swift test --filter LiveAccountTests`.

## Conventions

- Tests use Swift Testing.
- No UI here. App Intents, MCP and the action layer are BrickWorkspace's.
