# Fixtures

Written by desktop BrickStore 2026.9.1 (built from `Repos/BrickStore`) through its MCP server
(`document_import_bl_xml`, `document_edit_lots`, `document_add_lots`, `document_save`, `document_export_bl_xml`),
against catalog changelog 464939.

- `input.xml` (hand-written BrickLink XML) → imported → `imported.bsx`, `imported-export.xml`
- `imported.bsx` + edits + an added lot → `edited.bsx` (DifferenceBaseValues)
- `escaping.bsx`: quotes, tabs, CR/LF, `]]>` in text and attributes
- `eur-markers.bsx` (hand-written: EUR, marker, dates, base values) → reopened/saved → `eur-markers-qt.bsx`
- `legacy-brickstock.bsx` (hand-written BrickStock file: no currency, OrigQty/OrigPrice, changelog renames,
  foreign GuiState, trailing garbage); `legacy-usd.bsx` is a variant Qt opens without a modal → `legacy-usd-qt.bsx`

To regenerate: build `Repos/BrickStore` with Homebrew Qt (`cmake -G Ninja -DCMAKE_PREFIX_PATH=/opt/homebrew/opt/qt`,
in `~/Library/Caches/agent-scratch`), `defaults write org.brickstore.BrickStore MCP.Permissions -int 31`, launch it, then POST
JSON-RPC `tools/call` to `http://127.0.0.1:45111/`. Opening a file with unknown/changelog-fixed lots shows a modal that blocks MCP.

## Account/

Recorded from a real account on 2026-11-29 (`LiveAccountTests` with `BRICKLINK_RECORD_DIR`), trimmed and scrubbed
(names, usernames, emails, addresses, order/lot/list ids). Line endings and layout are as served (CRLF for the `.asp` XML).
Parts the account didn't exercise are synthetic and marked with a comment in each file:
- `store.xml`: 3 recorded lots + 2 synthetic (tier prices, cost, stockroom, sub-condition, timestamped `DATEADDED`)
- `orders-received.xml`: 3 recorded orders + 1 synthetic with upstream's quirks (unescaped `&`, `1,752`, payment status)
- `orders-placed.xml`, `storecart.json`, `globalcart.html` stores: synthetic (no placed orders; cart was empty)
- `order-detail.html`: buyer/seller tables only; the buyer's phone is made up (it was empty)
- `wantedlists.html` / `wantedlist.xml`: recorded, plus a synthetic empty list and a priced item with remarks

Real-data facts: `filledPct` is already 0...1, `totalLeft` can be -1, wanted-list `MAXPRICE` is -1 for "none" and
`CONDITION` is `X` for "any", the cart var is `GlobalCartInfo`, the session JSON has only `sessionToken`, and "no orders" is
a 302 to a *relative* `orderExcel.asp?error=EOF&…`. To re-record:
`BRICKLINK_ACCESS_TOKEN=… BRICKLINK_RECORD_DIR=~/Library/Caches/agent-scratch/BrickStoreKit/rec swift test --filter LiveAccountTests`.

`imported-export.xml` and `imported-from-xml.bsx` are golden files of BrickKit's own writers (element order, `Purpose`,
`GuiState`, a lot with an unknown color is raw as a whole), no longer the desktop app's bytes. `edited.bsx` has its sale
changed from -20 to 20: BrickLink doesn't allow negative sales.
