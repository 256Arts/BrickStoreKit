# BrickStoreKit

Non-UI core for BrickStock (`../BrickStock`). Swift package, iOS/macOS 27, Swift 6.
Verify: `swift test`, and `xcodebuild -scheme BrickStoreKit -destination generic/platform=iOS build`.
This repo is public: no secrets, unscrubbed account data or personal paths in commits.

## Reference

A rewrite of the Qt app [rgriebl/brickstore](https://github.com/rgriebl/brickstore) (GPL-3), checked out read-only at
`../BrickStore` if present. Port behaviour and formats, not structure:
- Catalog DB: `src/bricklink/database.cpp` (BSDB chunks, LZMA-alone — use Apple's Compression, not lzmadec)
- `.bsx`: `BrickStoreXML.rnc`, `src/bricklink/io.cpp`, `src/common/documentio.cpp`
- Account/web: `src/bricklink/{core,store,order,cart,wantedlist,priceguide,picture}.cpp`
- MCP tools to mirror: `src/common/mcpapi.cpp`, `src/bricklink/mcpapi.cpp`

## Catalog DB (`Sources/BrickStoreKit/Catalog`)

- `database-v12.lzma` = 64-byte SHA-512 of the *decompressed* DB + an **LZMA-alone** stream (not xz);
  Apple's `.lzma` decoder accepts it. Upstream's `HashHeaderCheckFilter` hashes the compressed bytes and
  compares with `!=`, so it never really verifies; `Database.decompress` checks it properly.
- QDataStream quirks: `float`s are stored as 64-bit doubles; QString = byte count + UTF-16LE,
  `0xffffffff` = null; QColor = int8 spec + five uint16; chunks are padded to 16 bytes and repeat their header as a trailer.
- Design: the decompressed file stays `mmap`ed. Colors/categories/types/changelog are decoded eagerly. `Item` is a
  handle (database + index) over a 20-byte `ItemRecord`; names and lists decode lazily (`PackedArray`). Models live under
  the `BrickLink` namespace to avoid SwiftUI `Color` clashes.
- Nov 2026 DB: 212k items, 64 MB unpacked. Load + index validation is ~25 ms in release on an M-series Mac,
  with +9 MB footprint. Debug builds are ~50× slower. Real-DB tests download once to `~/Library/Caches/BrickStoreKitTests`
  (`BRICKSTORE_DATABASE` overrides that path).

- Search: `CatalogIndex` (`CatalogSearch.swift`) = one folded "id name alt-ids" byte string per item + PCC map (~15 MB,
  built in ~0.12 s release), linear `memmem` scan (~13 ms for the whole catalog). `ItemQuery` ports `ItemModel` filters/terms.
  `MappedFile.utf16String` memcpy-transcodes; per-unit decoding was ~13× slower.

## Inventories (`Sources/BrickStoreKit/Inventory`)

- `BrickLink.Lot` (value type, `id` = session identity) + `Inventory` (lots, currency, difference base keyed by lot id).
  Unresolved items/colors keep their raw refs in `Lot.incomplete`; `Database.resolve` ports `Core::resolveIncomplete`.
- `.bsx` and BrickLink XML writers match `QXmlStreamWriter` byte for byte; fixtures in `Tests/.../Fixtures` come from the
  desktop app (see its README). Deliberate divergence: legacy `OrigQty`/`OrigPrice` are per item (upstream leaks them to later items).
- Table model: `LotField` (= `DocumentModel::Field`: titles, sort, filter text, setters), `Inventory.Row` (lot + index + base),
  `LotComparator`, `Statistics` (incl. `Lot.errorFields` / `Row.differenceFields`, per-cell `Row.isChanged(_:)` + `baseRow`). `Filter.parse` ports `filter.cpp` plus `field:value`/`qty>5` shorthand, unquoted multi-word tokens, implicit `and`.
- Purpose: `Inventory.recordedPurpose` (`Purpose` attribute on `<Inventory>`) else `inferredPurpose` (lot ids → Store,
  else Collection). New inventories = Collection; `XMLImport.purpose` (store/lot ids → Store, wanted fields → Build, order →
  Purchase); `saveToLibrary` records it; `Workspace.purpose(for:)` for BrickLink sources (received orders → Store).
  `Lot.have` (`<Have>`, wanted-list `QTYFILLED`) isn't a store change but counts for `hasChanges`. Both are ignored by the desktop app.
- Edits: `BrickLink.InventoryEdit` (enum, ports `Document`/`DocumentModel` actions) is the one operation layer for the app,
  App Intents and MCP. `Inventory.apply(_:)` is pure; `InventoryDocument.apply(_:)` wraps it in one snapshot undo step (none if
  nothing changed; throws before changing anything). Async helpers fetch price guides / `ExchangeRates` (ECB + FloatRates) first.
  Merging (`LotMerge.swift`), part-out (`Item.partOut`) and `CSVImport` live alongside. Upstream `textimport.cpp` is the catalog
  DB builder, not a user import — not ported.

## Pictures and price guides (`Sources/BrickStoreKit/{Pictures,PriceGuide,Cache}`)

- `PictureCache` / `PriceGuideCache` actors: memory LRU → SQLite `DiskCache` (Caches dir) → network. Keys are
  `(type, id, color[, vat])` values, not database indexes, so caches survive catalog swaps. `SharedFetches` dedups
  concurrent loads; a cancelled caller detaches, the fetch is cancelled when nobody waits.
- Downloaded pictures get their border-connected white made transparent before caching (`BackgroundRemoval.swift`);
  interior white (white parts) stays opaque.
- Price guides come from `api.bricklink.com/api/affiliate/v1/price_guide_batch` (key: `Database.apiKeys["affiliate"]`),
  batched ≤500 per request / ≤100 ms wait, one VAT type and one request at a time. API naming trap: `total_quantity` = lots,
  `unit_quantity` = items. Pictures are stored as served (PNG); 404s are cached as "no picture" for a day.
- `BRICKSTORE_LIVE_TESTS=1 swift test --filter LiveTests` hits BrickLink for real.

## Documents (`Sources/BrickStoreKit/Documents`)

- `Workspace` (shared by all windows, and later the action layer/MCP) owns `DatabaseStore`, `Library`, `RecentFiles` and one
  `InventoryDocument` per open `InventoryID` (`.library(fileName)` / `.recent(bookmark UUID)`).
- `InventoryDocument` owns its `UndoManager`. Edit through `modify(_:_:)` (snapshot undo, cheap since lots are values),
  and it autosaves after 2 s. All file I/O goes through `FileCoordination` (NSFileCoordinator, off the main actor).
- `Library` = iCloud container `Documents` (NSMetadataQuery), falling back to local Documents when there's no ubiquity container.

## Account (`Sources/BrickStoreKit/Account`)

- Auth is not a web login: the user pastes a BrickStore *access token* (171 base64url chars, from
  `WebPage.accessManagement`), exchanged at `account.prod.member.bricklink.info/.../verify-and-create-session` for a session
  token sent as `x-bl-session-token` (+ BrickStore's `x-bl-tpa-client-id`). `AccountClient` (actor) disables redirects to spot
  302→`auth/sign-in?`/401, re-signs in once and retries. Token in `KeychainCredentialStore` (iCloud-synced, local fallback).
- `BrickLinkAccount` (@Observable, owned by `Workspace`): single-flight `Remote<V>` downloads for store, orders, carts, wanted lists;
  orders merge into a plist cache in Caches. Addresses are fetched on demand (upstream fetched every order's page).
- Uploads match upstream: XML + page URL (`Upload`) for pasteboard + browser; there is no upload API for the token.
- Account inventories open as documents: `InventoryID.brickLink(Source)` (store/order/cart/wanted list) → a `.bsx` working copy in
  `Application Support/BrickStoreKit/BrickLink` + `index.plist` (titles). `Workspace.open/download/discard/saveToLibrary(_:)`;
  `Workspace.signOut()` deletes them. Re-downloading reloads an open document (drops its undo); `Workspace.refresh(_:)` is what
  the app calls: the store merges (`Inventory.sync(withStore:)`, `StoreSync.swift`: three-way per field against the difference
  base, matched by lot id; quantities merge as deltas; same-field conflicts keep local + land in `Inventory.conflicts`, session-only),
  read-only sources are replaced after saving an edited copy to the library.
- Fulfillment (`Fulfillment.swift`): `Order.step(isPicked:)` (paid → pick/ship, packed → ship, pending…ready → await
  payment), `Workspace.fulfillmentQueue()`/`actionableOrderCount`, `updateOrdersReportingNew` (nothing on a first download).
  `PickProgress` (`workspace.pickProgress`): picked lot positions (order XML order) per order ID in `NSUbiquitousKeyValueStore`
  (`pick.<id>`, JSON, last write wins, pruned after 120 days); tests/screenshot runs use `DefaultsPickProgressStore`.
  Order status can't be changed: no known endpoint for the session token, and upstream never POSTs it.
- Fixtures in `Fixtures/Account` are recorded + scrubbed, with marked synthetic parts (see its README; it lists real-data quirks).
  Live: `BRICKLINK_ACCESS_TOKEN=… swift test --filter LiveAccountTests`.

## Actions and App Intents (`Sources/BrickStoreKit/{Actions,AppIntents}`)

- `WorkspaceActions` (`workspace.actions`, @MainActor) mirrors the upstream MCP tools: catalog query/schema/price guides,
  list/read/create/open/save inventories, add/edit/remove lots (by row, one undo step, validated first), BrickLink XML
  import/export, part-out. Inputs are typed (`ItemReference`, `ColorReference`, `LotChanges`); outputs are sparse `Codable`
  (MCP: encode with `.convertToSnakeCase`). `ActionError` is `CustomLocalizedStringResourceConvertible` for Siri.
- Deliberate divergences: inventories are addressed by `InventoryID.description` (`library:X.bsx`), not open-document index;
  listing covers library + recents + BrickLink copies; adding a lot of a colored item type requires a color (upstream silently
  used "(Not Applicable)"); catalog `year_min`/`year_max` keep upstream's overlap semantics (unlike `ItemQuery`).
- Intents/entities: `ItemEntity` (`P3001`), `ColorEntity` (BrickLink id), `InventoryEntity` (IndexedEntity; only inventories go
  to Spotlight, not 212k items), `OrderEntity` (order number; from the account's cached orders). Package = `BrickStoreKitAppIntents`; the app owns `AppShortcutsProvider`, calls
  `registerForAppIntents()` in `App.init`, shows `Workspace.requestedInventory`, and calls `updateSpotlightIndex()`.

## MCP server (`Sources/BrickStoreKit/MCP`, macOS only)

- `MCPService` (@Observable; the Mac app starts/stops it from Settings) → `MCPHTTPServer` (Network's `NetworkListener`,
  loopback interface only, Host/Origin checked) → `MCPServer` (JSON-RPC: initialize/ping/tools/list/tools/call, batches)
  → `MCPTool` list (`MCPTools.swift`), which only calls `WorkspaceActions`. Not the MCP Swift SDK: it has no HTTP listener
  (needs a web framework + several packages) and we need four methods.
- Transports as upstream: Streamable HTTP `POST /` (also `/mcp`), legacy SSE `GET /sse` + `POST /message?sessionId=`.
  Default port 45111. `MCPPermissions` = upstream `Config::McpPermission` groups.
- Tool names/argument names match upstream. Divergences: inventories by `id` (old `index` = position in `document_list`, or a
  title, still works); no `document_import_ldraw`; `catalog_query` adds `text`/`limit`; `document_create` adds `name`/`currency_code`;
  `document_export_bl_xml` returns `xml` without `file_path`. Unknown/disabled tools are JSON-RPC -32602 errors.

## Conventions

- Tests use Swift Testing.
- No UI here except App Intents entities/intents (`AppIntentsPackage`), so the host and MCP share them.
- App Intents and the MCP server call one action layer — never duplicate logic per surface.
