# BrickStoreKit

The non-UI core of [BrickStock](https://github.com/256Arts/BrickStock), a BrickLink inventory manager
for iPhone, iPad and Mac.

A Swift rewrite of the core of [BrickStore](https://github.com/rgriebl/brickstore) by Robert Griebl, on top of
BrickKit (catalog, inventories, caches; re-exported):

- **Catalog**: BrickStore's prebuilt BrickLink catalog database, converted to BrickKit's catalog
- **BrickLink account**: store inventory, orders, carts and wanted lists, with three-way store sync
- **Price guides** from BrickLink's affiliate API
- **Actions** shared by App Intents and a local MCP server (macOS), mirroring BrickStore's MCP tools

Swift 6, iOS/macOS 27. Run `swift test`; tests that hit BrickLink are opt-in (see [AGENTS.md](AGENTS.md)).

## License

Derived from BrickStore, © 2004–2026 Robert Griebl, licensed under the
[GNU GPL v3](https://www.gnu.org/licenses/gpl-3.0.html).
It is released under the same license; see [LICENSE](LICENSE).

All data from [bricklink.com](https://www.bricklink.com) is owned by BrickLink. BrickLink and LEGO are
trademarks of the LEGO Group, which does not sponsor, authorize or endorse this software.
