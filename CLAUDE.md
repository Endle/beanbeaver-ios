## Project layout

Single Xcode app + a local Swift package wrapping the Rust core. (The cross-repo
license split and core-tag pinning live in `../CLAUDE.md` — not repeated here.)

| Path | Role |
|---|---|
| `BeanBeaver/BeanBeaver/` | The SwiftUI app (Xcode project `BeanBeaver/BeanBeaver.xcodeproj`). All app code. |
| `BBReceiptKit/` | Local Swift package over the Rust core. `Sources/BBReceiptKit/ReceiptScanner.swift` = thin Swift API; `Sources/.../Generated/` (uniffi bindings for **both** namespaces + `CoreVersion.swift`) and `Frameworks/*.xcframework` are git-ignored, produced by `build-xcframework.sh`. |
| `src/` + `Cargo.toml` | Root Rust crate `beanbeaver-ios-ffi-build`: **build-only**; `lib.rs` is empty. Pins **`bb-mobile-ffi`** (the library that ships — it carries the parse core inside it) *and* `bb-receipt-ffi` (for `batch_e2e.rs`) — **the two must agree on the core version**. Hosts two bins — `uniffi-bindgen` (codegen) and `batch_e2e` (host harness) — whose **sources live in `shared/`**, compiled here via `[[bin]] path`. |
| `shared/` | **Git submodule** — [`beanbeaver-mobile-util`](https://github.com/Endle/beanbeaver-mobile-util), the assets iOS and Android genuinely share: `scripts/compare-e2e.py`, `scripts/fetch-models.sh`, `src/bin/uniffi-bindgen.rs`, `src/bin/batch_e2e.rs`. See "The `shared/` submodule" below. |
| `build-xcframework.sh` | Builds core → xcframework + regenerates the Swift glue & `CoreVersion.swift`. Rerun after bumping the tag. |
| `models/` | PP-OCRv5 ONNX (det/rec + textline orientation). |
| `scripts/` | E2E / perf harnesses — see `scripts/README.md`. |
| `tests/receipts_e2e/` | Fixtures: `<stem>.jpg` + `<stem>.expected.json`. |

App code under `BeanBeaver/BeanBeaver/`, by concern (open the file for detail):

- **Entry / shell** — `BeanBeaverApp.swift` (entry); `ContentView.swift` (tab shell, presentation state, export alert and launch routes); `SettingsView.swift`, `ReceiptResultView.swift` (also `ReceiptCard` and `AccountingDetailsCard`), `OriginReceiptView.swift`, `ScanTimingsView.swift`, and `ReceiptPreviews.swift` hold their own surfaces; `RootTab.swift` (the three tabs, the raised Scan button, `BBLayout`); `HomeView.swift` (the home screen).
- **Scan pipeline** — `ReceiptPipeline.swift` (`BatchRunner`, `-autoRunBatch`), `ReceiptScanService.swift` (shared serial OCR worker), `ReceiptCaptureStore.swift`, `ReceiptBatch.swift`, `ReceiptPersistence.swift` (Codable mappings), `DocumentScanner.swift`, `BatchImportView.swift`.
- **Export / sync** — `LedgerExport.swift` (exporter seam), `LedgerSettingsView.swift` (the "Export" page), backends `GitHubLedger.swift` / `GitHubDeviceFlow.swift` / `FilesLedgerInbox.swift`, and `MoneyManagerExport.swift` / `MoneyManagerWorkbook.swift`.
- **Support** — `Entitlements.swift` (`isPremium` seam); `DebugInfoStore.swift` (+`DebugInfoListView`) and `DataDump.swift` (+`DataDumpView`) = in-app debug capture; `ReceiptSlip.swift` (the header slip, `TornEdge`, `AmountPrivacyEye`, `DisplayAmount`); others self-named (`Keychain`, `Theme`, `ZoomableImageView`, `PhotoSaver`, `LaunchTiming`).

**New files must be added to `project.pbxproj` by hand.** The project uses
explicit file references with a hand-rolled id scheme (`1B…NN` =
`PBXFileReference`, `1C…NN` = `PBXBuildFile`), not Xcode 16's
`PBXFileSystemSynchronizedRootGroup`, so a `.swift` file dropped in the folder
is invisible to the build until it is listed in four places: the two sections
above, the group listing, and the compile phase. Ids are 24 hex characters —
a short one parses but Xcode will not open the project.

## The `shared/` submodule

Four build/test assets used to exist twice across this repo and
`beanbeaver-android` (or once, and should have existed twice). They now live in
[`beanbeaver-mobile-util`](https://github.com/Endle/beanbeaver-mobile-util) and
both apps consume them as a submodule at `shared/`.

**Clone with `--recurse-submodules`**, or run `git submodule update --init`. An
empty `shared/` is not a soft failure: the `[[bin]]` paths in `Cargo.toml` point
into it, so cargo dies on a missing manifest path and `build-xcframework.sh`
never reaches codegen. CI checks out with `submodules: true`.

The two `.rs` files are **source assets compiled into this package**, not a crate
dependency — deliberately. `batch_e2e.rs` imports `OcrSession`, `Phase`,
`ScanTimings` and `ReceiptWarningKind` from `bb-receipt-ffi`, so it builds
against *this* repo's pinned core tag and Android can sit on a different one.
Same reasoning for `uniffi-bindgen.rs` and the `uniffi` 0.28 pin.

So a breaking core FFI bump can require a change in `beanbeaver-mobile-util`.
Fix it there, push, then move this repo's pointer:

```bash
cd shared && git pull origin main && cd ..
git add shared && git commit -m "chore(shared): bump beanbeaver-mobile-util"
```

**This repo gained `batch_e2e` in the move** — a host harness it never had. It is
what `scripts/host-e2e.sh` drives, and CI type-checks it (`cargo check --bin
batch_e2e`) so a core bump here can't silently break Android's CI, which actually
runs it.

## The app opts out of iOS 26's design language

**`UIDesignRequiresCompatibility` is `true`** in `BeanBeaver/BeanBeaver/Info.plist`,
which makes the whole app render with the pre-iOS-26 look. It is there for one
reason: the tab bar.

The design calls for a **flat, full-width, opaque bar flush to the screen edge**
with a raised Scan circle sitting on it. On iOS 26 the system tab bar is a
floating inset glass capsule, and it is not configurable — this was established
by screenshot, not by reading documentation:

| Attempt | Result under iOS 26 |
|---|---|
| `UITabBarAppearance` + `configureWithOpaqueBackground` + `backgroundColor` | **pixel-identical output**, silently ignored |
| `UITabBar.appearance().unselectedItemTintColor` | ignored; the unselected item stays near-black instead of the design's grey |
| the flag | flat full-width bar, outlined icons, grey unselected item, no selection pill |

So there were three options: accept iOS 26's capsule and the four visual
differences it brings; hand-roll a bar and lose `TabView`'s accessibility,
selection semantics and safe-area handling; or set the flag. The flag was chosen
because it keeps the real `TabView` and every platform behaviour with it.

**Two things follow, and both are load-bearing.**

**1. The flag and `TabBarAppearance` are a pair.** The flag restores the flat bar
*and* restores the appearance proxy's authority over it. The flag alone gives a
correctly-shaped bar with **no fill at all**, transparent over the canvas with
nothing separating it from the content — which looks like a bug and is easy to
misdiagnose as a palette problem. `TabBarAppearance.apply()` (called from
`BeanBeaverApp.init`, before any window exists) is what paints it.

**2. This flag has an expiry date.** Apple ships it as a transitional aid for
apps that need a release cycle to adapt, and documents it as going away in a
future SDK. When it does, the app will silently start rendering with iOS 26's
design — nothing errors, nothing fails to build. What breaks, in order:

- the tab bar becomes a floating capsule and `RootTabBarAction`'s 15pt offset no
  longer fits it;
- `TabBarAppearance` becomes inert, so the bar loses the receipt palette;
- **`BBLayout.scanButtonClearance` becomes wrong by ~59pt.** The floating bar is
  *not* in the safe area and covers what is beneath it, so 24pt of clearance
  leaves the privacy footnote and both pinned export footers underneath the
  glass. It was 83pt for exactly that reason before the flag.

If a build ever comes back looking like the screenshots in the redesign PR
(#79) rather than the design, check this flag first.

## The tab shell

Home · Scan · Settings, in a real `TabView`. Three things are not obvious from
the code:

- **Scan is an action wearing a tab item.** Selecting it opens the document
  camera and leaves you on the tab you were already on — see
  `ContentView.tabSelection`. So there is no scan screen to restore, and
  Spending, Receipts and Import stay pushes *inside* Home rather than becoming
  tabs of their own. Its tab item is a **label with no icon**: the raised circle
  covers that slot, and `camera.viewfinder`'s lower brackets poked out from under
  it, which reads as a rendering fault.
- **The raised Scan circle is drawn, not configured.** `UITabBar` has no raised
  centre item, so `RootTabBarAction` overlays one on the middle slot. The tab
  item underneath stays live and does the same thing, so a metrics change
  mispositions a circle over a control that still works rather than breaking
  navigation.
- **Only the raised button needs bottom clearance, not the bar.** The bar is in
  the safe area, so the platform already stops content above it; the circle,
  drawn over the bar, is what a pinned export footer collides with. That is all
  `BBLayout.scanButtonClearance` is for — see the flag section above for what it
  has to become if the flag goes.

**The scan result is a full-screen modal over the whole shell**, bound to "the
pipeline is not idle" so scanning, failure and result are one presentation
rather than three. `Done` remains withheld while scanning. `ReceiptPipeline.reset()`
now invalidates the request ID, so a late completion cannot reopen the result or
record a dismissed scan. Synchronous Rust OCR itself runs to completion.
The cover owns one `ResultSheet` enum for editor, original, export settings,
JSON, and sharing; all five presentations attach inside the cover.

**`Info.plist` is a partial, merged with the generated one.** The target keeps
`GENERATE_INFOPLIST_FILE = YES`; the checked-in file supplies only the keys the
`INFOPLIST_KEY_*` mechanism will not accept, and Xcode merges the generated keys
on top. Verified rather than assumed — the built `Info.plist` carries the flag
*and* `NSCameraUsageDescription`, `NSPhotoLibraryAddUsageDescription`,
`UILaunchStoryboardName` and the rest. If that merge ever stopped happening the
app would lose its camera usage description and die on the first scan.

## The warm palette is light-mode only, on purpose

`Theme.swift`'s `bbCanvas` / `bbCardFill` / `bbInk` / `bbInkSecondary` /
`bbInkTertiary` / `bbHairline` are **pairs**, and the dark half of each is the
system colour the app used before. Dark mode was not designed, and inventing a
warm dark palette here would be a guess that ships; this way a dark build is
unchanged and a light build is the redesign. Anything derived from these — the
torn edge, the hairlines, the bar fills — follows automatically.

Two rules that came from contrast measurement, not taste:

- **`bbInkSecondary` (68%) is the floor for text under 18pt.** It clears 4.5:1
  on the card and the lighter values tried first did not.
- **`bbInkTertiary` (45%) is non-text only** — rules, chevrons, bar fills. Don't
  reach for it to quieten a label.

Scope: the redesigned surfaces (Home, Spending, Receipts, the scan result and
their pushes). `Form`-based pages — Settings, Sync — stay platform-standard.

## Spending is computed in shared Rust

`SpendSummary.swift` no longer contains the arithmetic. It lives in
`spend-core` (beanbeaver-mobile-util), reached through the **`bb_mobile_ffi`**
UniFFI namespace, so this app and `beanbeaver-android` compute spending from one
implementation instead of two hand-synced ports. Its public Swift surface is
unchanged, so no view moved.

What stays here is genuinely this platform's:

- **the projection** — `SpendRecord` → `SpendInput` (`SpendRecord.spendInput`),
  including resolving `scannedAt` to a local calendar date. That needs a
  timezone database *and* the offset in force at that instant; `Calendar.current`
  has both and gets DST right, which is why Rust takes a resolved date rather
  than an epoch timestamp.
- **re-attachment** — Rust identifies a receipt by id (`UUID.uuidString`) and an
  item by index; the views want the app's own `SpendRecord` / `ReceiptItem`
  objects back (`SpendItemEntry.reattached(in:)`).

`BudgetPrefs` keeps its `UserDefaults` storage, but **nothing reads it any
more** — the monthly budget was removed from this app with the tracker shift
(see `SpendingView`). It and the three `spend_*_budget_root` functions behind it
are deliberately left in place until `beanbeaver-android` drops its own budget
UI; android pins its own `bb-mobile-ffi` tag, so nothing there breaks meanwhile,
and whoever does that catch-up removes both sides together.

**The two figures under the slip's total are `spend_month_facts`** — the daily
average, what the same stretch of last month came to, and the two windows so the
view can name them ("Aug 1–21", "Jul 1–21") without re-deriving a month boundary
in Foundation. A separate call rather than fields on `spend_month`, which takes
no date and is pure over records; the cost is a third FFI crossing on the one
screen that needs all three.

**The weekly trend is `spend_trend`**, one call per screen returning the six
weekly points, the mean, the week-over-week delta and the rolling 30-day figure,
for all spending or one category. Both screens draw it as **bars** (`TrendBars`),
not the line `TrendChart` still provides: six weekly buckets are discrete totals,
and a line both implies readable values between them and hides that the newest
bucket is a partial week. Two things about it are easy to get wrong:

- `firstWeekday` is ICU numbering (`1 = Sunday`), which
  `Calendar.current.firstWeekday` gives directly. Kotlin's `DayOfWeek` is
  `MONDAY = 1` and must be converted — silent when wrong.
- The delta is **week-to-date against the same span last week**, not the newest
  bucket minus the one before. The newest bucket is a partial week six days out
  of seven, so the naive comparison reads as a steep fall every Monday.

**Masking hides the charts, not just the figures.** `hideAmounts` is on by
default and a line whose height encodes dollars leaks the shape of a month even
with every figure replaced by `$•••`. `TrendChart.masked()` is the placeholder
that keeps the card from jumping when the eye is tapped.

**Don't re-add arithmetic here** — a second implementation's opinion is the thing
that was just deleted. Shared arithmetic stays covered by `spend-core`'s Rust
tests. `BeanBeaverTests` covers the Swift store, persistence, scan lifecycle,
and cache invalidation; `-dumpSpending` remains a diagnostic route.

### Screens read spending through `SpendStore`, never `SpendSummary`

**`SpendSummary.month(_:from: store.records)` and its siblings must not appear in
a view.** Every one of them projects the whole corpus into `[SpendInput]` and
crosses the FFI, and every caller in a SwiftUI view is a **computed property** —
re-evaluated on each access, not once per body pass. That is not a small
constant: `SpendingView` read `summary` about twenty times per pass, and
`ReceiptsView`'s `monthChips` cost one crossing *per record per month* and was
re-read by every chip, while `categoryShare` — commented "one FFI call for the
whole list rather than a rollup per row" — was read once per row.

Use `SpendStore`'s memoized surface instead: `monthIds`, `defaultMonthId`,
`monthId(for:)`, `records(inMonth:)`, `month(_:)`, `facts(_:)`, `trend(_:)`,
`receipts(_:)`, `items(_:)`. Each is the same value `SpendSummary` returns; the
projection and the crossing happen once per change to `records` rather than once
per property access. `SpendSummary`'s `[SpendRecord]` entry points stay right for
a *subset* — one month, or a single record — where there is nothing corpus-wide
to memoize.

Measured with `-benchSpend` (`SpendPerf`), **Release**, iPhone 17 Pro simulator,
200 receipts over 8 months, one body pass:

| Screen | Before | Warm | Cold |
|---|---|---|---|
| `HomeView` | 3.3 ms | 0.002 ms | 3.4 ms |
| `SpendingView` | 34.2 ms | 0.016 ms | 3.2 ms |
| `ReceiptsView` | 132.3 ms | 0.106 ms | 7.6 ms |

At 800 receipts the "before" column is 14.1 / 180.3 / 542.1 ms. A 60 Hz frame is
16.7 ms. **Warm** is every pass that is not the first after a change — a scroll,
the privacy eye, a chip, a push and a pop — and is the case that was dropping
frames. **Cold** is the first pass after a scan or an edit; caching moves that
work from once-per-pass to once-per-change, it does not delete it, which is why
`HomeView` cold is unchanged and the other two still gain 10–17×.

Three things about the cache, all load-bearing:

- **It lives in `SpendCache`, held `@ObservationIgnored`.** Reading a memo writes
  to it, and an observed write during a view update is a re-render loop. The
  observed dependency stays `records`.
- **`revision` is the whole invalidation story**, bumped by `didChange()`, which
  every mutator funnels through. A mutator that skipped it would serve figures
  from before its own change. `facts` and `trend` additionally carry the calendar
  day, because they read the clock.
- **`-benchSpend` verifies before it times.** `SpendPerf.verify` compares every
  memoized figure against the uncached `SpendSummary` call it stands in for —
  totals, roots, leaves, record ids, buckets, trends, drill-downs — so a wrong
  cache key reports `verify: FAIL` rather than a fast wrong answer.

**`SpendPerf` is deliberately not `#if DEBUG`.** Its numbers are only meaningful
from a Release build, which is the configuration that would compile out. It is
launch-argument gated, like `-showAmounts` and `-lockPremium`.

**`beanbeaver-android` has the same shape and has not been fixed.** This is an
implementation change with no user-visible behaviour, so it is not a parity
obligation — but the projection-per-render is inherited from the same design and
is still there.

### Two pinned tags, and the pair matters

`Cargo.toml` pins `bb-mobile-ffi` (**what ships**) and `bb-receipt-ffi` (only for
`shared/src/bin/batch_e2e.rs`, which uses the core's Rust API). **They must agree
on the core version** — `bb-mobile-ffi` pins the core itself, and a mismatch
makes cargo resolve two copies, with the xcframework linking the wrong one.
`Cargo.lock` is committed, so a duplicate `bb-receipt-ffi` entry there is the
tell. `CoreVersion.swift` still reports the *core* tag, which is what governs
parse behaviour.

### One library, two namespaces

`build-xcframework.sh` builds `bb-mobile-ffi` into `libbb_mobile_ffi.a`, which
carries both crates' UniFFI scaffolding, so one bindgen run emits **two** Swift
files and **two** modulemaps — concatenated into a single `module.modulemap`,
since a modulemap file may declare several modules. Both `.swift` files compile
into the *same* Swift module, which is why every type `mobile-ffi` exports is
prefixed `Spend`: a name shared with the parse core (`ItemTag`, `ReceiptItem`,
`Phase`, …) would be a redeclaration. The script hard-fails if bindgen emits
only one namespace — see `use bb_receipt_ffi as _;` in beanbeaver-mobile-util,
which is load-bearing and silent when removed.

## Working notes

- We always develop on an Apple-silicon (M-chip) MacBook, so the **x86_64 simulator
  slice is never needed** — don't build it (`INCLUDE_X86_SIM` stays off) and don't
  expect it in the xcframework. A plain `-destination 'generic/platform=iOS Simulator'`
  build fails to link x86_64; build the simulator with `ARCHS=arm64 ONLY_ACTIVE_ARCH=YES`
  (or target a specific arm64 simulator). Device builds are arm64 and unaffected.

- **After `build-xcframework.sh`, do a `clean` build — Xcode will not relink on its
  own.** The script replaces `sim.a`/`device.a` in place and the xcframework path
  never changes, so the incremental build sees no dirty input: `xcodebuild … build`
  prints **BUILD SUCCEEDED** and keeps the *previous* core inside
  `BeanBeaver.debug.dylib`. Everything else lies convincingly — `CoreVersion.swift`,
  `Cargo.lock`, and the `.a` itself all report the new tag while the app runs the old
  one, so a core bump looks like it silently had no effect. Verify what actually got
  linked:

      strings <App>.app/BeanBeaver.debug.dylib | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$'

  A stale build installs on a device perfectly happily, so check this before trusting
  any on-device or simulator result that is supposed to exercise a new core.

- **Export page vs. general Settings — where UI config lives.** The **Export page**
  (`LedgerSettingsView` — the Settings row "Export destinations", and every
  "Set Up Export…" / "Export Settings…" action on the result, batch and Receipts
  screens) is the single place to pick *and* configure the
  downstream exporter — beancount destinations (GitHub PR, Files inbox) and the Money
  Manager Excel export today. It's a **"select one exporter" picker showing only the
  chosen exporter's detail**, so it stays short as targets grow: add a target as a
  `SyncExporter` case + `switch` arm, not another stacked section. **General
  `SettingsView`** (app/device prefs) holds only *cross-cutting* output prefs that span
  services — e.g. the "Save details file" `.json` sidecar toggle (applies to every file
  backend: Files/Dropbox/GitHub). Rule: one exporter's own target config → Export page;
  anything spanning services → Settings.

- Avoid using macro #if DEBUG - think twice that if it's necessary

- **Reading the camera/scan log from a device.** `Logger.scanner` (camera
  presentation and VisionKit's delegate callbacks) and `ReceiptPipeline`'s
  `scan` category log at `.notice`, so they persist and are in any
  `log collect`. Collecting from an attached phone needs root, so the user runs
  it:

      sudo /usr/bin/log collect --device-udid <UDID> --last 20m --output xv.logarchive
      /usr/bin/log show xv.logarchive --style compact \
        --predicate 'subsystem == "com.beanbeaver.BeanBeaver"'

  Widen to `process == "BeanBeaver"` to see VisionKit's own lines around them —
  the document camera runs in-process. Use `/usr/bin/log`: in zsh a bare `log`
  is a builtin.

  Added after a 2026-10-11 stall on iOS 27.0.1 where VisionKit's finish button
  did nothing and no app state could say whether the tap ever reached
  `didFinishWith`. A good scan logs `camera requested`, `camera … created` and
  `camera cover appeared`, then `camera … finished`, `scan started`,
  `scan done`. Where it stops locates the fault: no `finished` means VisionKit
  never called back, and `requested` without `appeared` means SwiftUI never
  presented the camera.


## Item history

Settings → Debug → "Turn on price history" enables Home → Items; it is off by
default, persisted per device with `PriceHistoryPrefs.enabledKey`. Disabling it
closes the Items destination and hides its Home row, retaining receipts and links.
Home → Items searches saved receipts by name, printed code, and merchant.
`SpendStore.itemHistories` projects every record, including spending-excluded
receipts, through mobile-util's `spend_price_history` once per store revision.
The empty-query result is cached; search filters that result without another
FFI crossing. `ItemsView.swift` shows each merchant's figures separately,
labels inferred quantities, and links purchases back to the saved receipt.
Unknown purchase dates stay unknown; scan time is never substituted.

Purchase frequency counts distinct receipts, not item lines or quantities.
The history shows one entry per receipt, retaining its matching lines as details;
separate receipts on the same date remain separate occasions. Price comparisons
require priced observations from at least two receipts at that merchant. A single
receipt with repeated lines says "One purchase so far". The shared Rust output
remains line-level; `purchaseOccasions` groups it for presentation without changing
the receipt or duplicating shared price arithmetic.

User renames and links live in `spend.json` as `HistoryLink` values, with one
persisted undo snapshot. They identify merchant/product keys rather than line
indices. Results and source indices are rebuilt after receipt edits/deletions.
Older stores decode missing links as empty. `StoredGiftPurchase` preserves the
item's full gift-card metadata so restarting cannot turn an excluded gift-card
purchase into a product price. It does not add gift-card management UI.

This first version uses mobile-util v0.1.33 and core v0.17.4. It has no package
size, weight, currency partition, or item-discount allocation; the screen states
that comparison requires matching currency and package size. Android rollout
is explicitly deferred at the user's request (2026-10-01).

## Stores

Home → Stores lists every merchant with the branches its receipts came from.
It answers three questions: a merchant's receipts across all branches, one
branch's receipts, and, through each page's item search, which branch an item
was bought at and what it cost there. It is not behind a Debug toggle. Its item
search opens the same `ItemHistoryView` that Items uses, so item history is
reachable from Stores even while the Items row is hidden.

The grouping lives in mobile-util's `store-locations` crate
(`spend_store_directory`): merchant = core family, else printed name; branch =
receipts that share a store number, postal code, non-toll-free phone or street.
`SpendStore.storeDirectory` memoizes it per revision, like `itemHistories`.
`locationByRecordId` feeds each record's branch into `spend_price_history`, so
`SpendMerchantPrices.locations` breaks a merchant's figures down by branch
without changing the merchant's own figures.

Persistence: `ReceiptResult.merchantDetails` is stored without `rawLines`, and
the key is written only when non-empty. Before this, details were dropped on
save. `SpendRecord.locationReadAt` is set at scan time. A record without it
predates stored details, and only those records are offered "Find Store
Addresses" (`StoreLocationBackfill`). That re-reads each photo on the shared OCR
worker and keeps only the details. A failed read leaves the record on offer; a
header with no branch marks it read. Review & Fix keeps details:
`reformat_receipt` round-trips them.

No geocoding and no network. "Which store has X" means "where you bought it",
from saved receipts, not current stock, and the screens say so. Android parity
is pending.

## Gift-card receipt persistence

`GiftCardPersistence.swift` owns the stored purchase/redemption records and
ordered tenders. `ReceiptResult`'s Codable implementation is shared by batch
drafts and spending records; missing `tenders` decodes as empty and missing item
`giftCard` as nil. Preserve source IDs, exact cents, original evidence, and
unresolved/corrected field lists. Evidence embeds its source text, so this does
not require persisting the full OCR text or detections. `ReceiptExportJSON`
includes the same metadata in its sidecar. No card matching or balance history
is inferred from these receipt observations.

`ReceiptEditDraft.itemsChanged` compares gift-card metadata too: otherwise two
identical packs with distinct activation references could be reordered without
Save detecting a change. Validate with `scripts/check-receipt-persistence.sh`
after building/installing the current simulator app. Android adoption remains
explicitly deferred at the user's request (2026-10-03).

Settings → Debug → Track gift card (`GiftCardPrefs.enabledKey`) defaults to off
and gates gift-card details, transaction links, and correction controls. It does
not discard parsed or saved metadata. Android remains deferred.

`GiftCardDetailsCard` is part of `ReceiptCard`, so scan results, saved receipts,
and batch details share the same display. It labels reported balances and
activation, keeps purchase price separate from face value, and exposes
unresolved/corrected fields. Transactions opens related merchant visits; original
evidence remains available in correction forms. `GiftCardTransactions` searches
by issuer, currency, and the full printed identifier (normalizing mask glyphs
only). Masked matches are explicitly uncertain, not tracked-card identities.
Purchase/pack references never identify later redemptions. Unknown dates sort
last, and multiple matching tenders remain one merchant visit.

Review & Fix → Gift-card payments edits existing redemption records; Items →
Item → Activation & face value edits existing purchase records. Leaf forms
apply to the surrounding receipt draft; only the receipt's Save runs Rust
`reformatReceipt` and persists changes. Keep source IDs and evidence intact;
Rust normalizes identifiers and records correction provenance. Blank optional
fields mean unknown. `GiftCardInput` parses decimal strings to exact Int64 cents
and rejects negatives, excess precision, and overflow instead of rounding.

The native regression script now terminates/relaunches the app and checks that
corrected payments and purchases still export with their evidence and provenance.

## Reliability boundaries and native tests

`JSONFile<Value>` is the shared disk boundary for receipts, batch drafts, and
imported rules. Missing files mean first launch; unreadable or undecodable files
block mutations and preserve the source bytes. Never replace a failed load with
an empty snapshot. Failed writes keep the latest in-memory state and publish a
persistent Storage needs attention notice with Retry. Retry reads a blocked
archive again, or writes the current snapshot after a save failure. There is no
automatic reset or deletion of damaged data. Spending writes remain off the main
actor, ordered, atomic, and drained on the scene's inactive/background transition.

`ReceiptScanService` serializes model loading and OCR on one worker queue shared
by camera and batch. Pausing a batch keeps an in-flight result; removing its
draft or discarding the batch rejects that completion. Camera reset invalidates
its request ID. Tests inject a controllable scanner, never delays into production
OCR. `record` returns the existing/new `SpendRecord.id`; camera edits and batch
edits carry that UUID rather than looking up a mutable or missing export ID.
Older batch archives recover the UUID by capture filename, falling back to export
ID for duplicate scans. A deleted record is not recreated by editing its draft.

`BeanBeaverTests/ReliabilityTests.swift` uses temporary directories and ephemeral
stores. It covers read/encode/write failures, retries, ordered writes, legacy
archives, warning kinds, nil/changing export IDs, stale scan completions,
pause/resume/retry, worker serialization, and cache invalidation including the
empty-store month rollover. `scripts/README.md` has the command. CI runs these
in the existing simulator job and retains the xcresult; live OCR and the native
gift-card save/relaunch checks remain separate integration checks.

Android review (2026-10-03): its stores also turn failed reads into empty data,
and edits locate records by the previous export ID. Individual draft removal
also lacks a completion-presence check. Its coroutine cancellation differs from
Swift, so discard/pause needs platform-specific tests rather than a literal port.
Those behavioral counterparts are deferred from this iOS-only reliability PR;
Android requires its own change and verification. No core/mobile-util pins change.
