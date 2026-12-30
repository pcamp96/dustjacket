# AI recommendations: game plan

Status: first implementation on branch `ai/recommendations` (2026-10-31). Written on Windows: the pure engine is compiled and tested on Linux, but the app has not been built in Xcode yet. See "Implementation status" at the end.

Three features, one engine:

1. **Shelf scan.** Photograph a bookstore shelf. Dustjacket finds the books on it and ranks them by how well they fit your taste.
2. **Find my wishlist.** In the same scan, flag any book or specific edition from your wishlist or Want to Read that's on the shelf, and show exactly where it is.
3. **"Would I like this?"** Pick any book (search, scan, Siri) and get a verdict with reasons drawn from your own library.

All three run on a shared **taste engine** built from the user's Hardcover library: ratings, statuses (Read, DNF, Ignored), reviews, tags, authors, series, the wishlist and owned editions.

## Platform: Apple Foundation Models, on-device and on Private Cloud Compute

Patrick has Private Cloud Compute (PCC) access through the App Store Small Business Program. From the WWDC26 sessions (verify against the shipping SDK):

| | On-device `SystemLanguageModel` | PCC `PrivateCloudComputeLanguageModel` |
|---|---|---|
| Context | 4K (26.0); 8K on newer devices (27.0) | 32K |
| Image input | Yes (27.0) | Yes |
| Reasoning | No | `.light` / `.moderate` / `.deep` (reasoning tokens count toward context) |
| `@Generable`, tools | Yes | Yes, same API |
| Limits | None, works offline | Daily per-user quota on the user's iCloud account (iCloud+ raises it); needs a network connection |
| Cost, keys | None | None. No backend, no API keys, end-to-end private |

Switching models takes one line: `LanguageModelSession(model: PrivateCloudComputeLanguageModel())`.

What this changes from the first draft:

- **No custom OCR pipeline as the main path.** Send the shelf photo straight to PCC with image input and get a structured list of spines back. Apple's Vision text recognition becomes a cross-check and fallback.
- **Room for real context.** 32K tokens fits the taste profile, the neighbor evidence, the wishlist and the review traits in one request.
- **No server and no privacy-policy rewrite.** The earlier Claude-backend option is dropped from the plan.

Constraints:

- **Requires the iOS 27 SDK.** The app currently targets iOS 26.0. Gate these features with `if #available(iOS 27, *)` instead of raising the minimum OS. Confirm the PCC minimum OS once the SDK is in hand.
- **Apple Intelligence devices only, for both models.** Other devices get the deterministic score and evidence with no AI prose and no shelf scan. Optionally keep a Vision-only shelf scan for them.
- **Quota handling is required UI.** Use `model.quotaUsage`: a persistent "nearing limit" label, disable the action when the limit is reached, and show `limitIncreaseSuggestion`. Apple advises against alerts here. Test with Xcode's "Simulate Apple Foundation Models Availability" option.
- **World knowledge is still not a source of truth.** Apple hasn't said what PCC knows about books. Hardcover data stays the ground truth, and every model-named book gets resolved against Hardcover before it's shown.

### Model routing

| Task | Model | Why |
|---|---|---|
| Read a shelf photo into spine guesses | PCC (image, `.light` reasoning) | Large image, many items, needs the bigger model |
| Mine each review into liked and disliked traits | On-device | Many small calls, no quota, run in the background after sync |
| Explain a "Would I like this?" verdict | PCC `.light`; on-device fallback | Better writing with the full evidence; falls back offline or at quota |
| Rank and explain a whole shelf | PCC, one call per scan | All candidates and the taste profile fit in 32K |

## Taste engine (deterministic core)

The math decides the score; the model explains it and handles the language and vision work. This keeps results consistent, testable and cheap on quota.

### Inputs (per user book)

| Signal | Source | Use |
|---|---|---|
| Rating | `user_books.rating` | Centered on the user's own average rating, so a 3★ from a harsh rater counts positive |
| Status | Read / DNF / Ignored / Want to Read | DNF and Ignored are strong negatives; Want to Read is a mild positive |
| Review text | `user_books.review` | Mined into traits (on-device, cached) |
| Tags / genres / moods | `books.cached_tags` | Main feature space |
| Author, series | contributors, series | Author affinity, "next in series" boost |
| Description | `books.description` | `NLContextualEmbedding` vectors, cached in SwiftData |
| Wishlist and owned editions | Hardcover lists / `edition_owned` | Wishlist finder targets; "you already own this" flags |

### Profile (cached, refreshed after sync)

- Tag affinity and author affinity weights.
- Description embeddings.
- Review traits: a `@Generable` struct with `liked: [String]` and `disliked: [String]` per review.
- Taste summary: a short paragraph ("Hard sci-fi with humor, character-driven fantasy, bounces off slow literary fiction"). The user can see and edit it in Settings.

### Scoring a candidate

1. Short-circuit if the book is owned, read or DNF'd, and say so.
2. Tag score, author score, the five nearest rated neighbors (embedding plus tags, weighted by rating), and series state.
3. Combine into 0–100 and map to a tier: **Right in your wheelhouse / Worth a try / Coin flip / Probably not for you**.

Pure Swift with unit tests.

### Explanation

Pass the tier, the top tags, the neighbors with their ratings and review traits, and the taste summary:

```swift
@Generable struct Verdict {
    @Guide(description: "2-3 sentences, cite only the books provided") var reasoning: String
    var lovedComparisons: [String]   // titles from the provided list only
    var watchOuts: [String]          // e.g. "it's 700 pages and you DNF long books"
}
```

Drop any cited title that isn't in the evidence set.

## Feature 1: "Would I like this?" (build first)

- **Entry points:** a button on `BookDetailView`, a search result action, and an App Intent ("Would I like *Piranesi* in Dustjacket") next to `ReadingIntents`.
- **UI:** tier badge, score bar, the AI paragraph, then "Because you loved…" and "Heads up…" rows with tappable covers. Actions: Want to Read, add to wishlist.
- **Fallbacks:** offline or at quota → on-device explanation; no Apple Intelligence → score and evidence only.

## Feature 2: shelf scan

### Pipeline

1. **Capture:** camera or `PhotosPicker`, high resolution. Offer a "move closer" hint when spines are small.
2. **Read spines (PCC, image input):**

   ```swift
   @Generable struct ShelfReading { var spines: [Spine] }
   @Generable struct Spine {
       var title: String
       var author: String?
       var publisherOrImprint: String?   // helps match editions
       var orientation: String            // spine or cover-facing
       @Guide(description: "Position on the shelf, left to right, starting at 1") var position: Int
       var shelfRow: Int                  // top to bottom, starting at 1
       var confidence: Double
   }
   ```

3. **Locate:** the model gives order (row and position), not reliable pixel boxes. For on-photo highlights, run Vision text recognition and match its text boxes to each spine's title. When no box matches, fall back to "row 2, 5th from the left".
4. **Resolve:** Hardcover search per spine, fuzzy title and author match, confident matches only. Throttle within Hardcover's rate limit, cache results, and fill in the results as they resolve.
5. **Score:** taste engine per match.
6. **Present:** the photo with tappable highlights colored by tier, and a ranked "Top picks on this shelf" list. Unmatched spines get "Couldn't read this one, tap to search."

Each scan costs one PCC call (plus one for a ranked summary if that's wanted). Show quota state on the scan screen.

## Feature 3: find my wishlist

Runs on every shelf scan at no extra quota cost, because matching happens in code against data the app already has.

- **Targets:** wishlist editions, Want to Read books, and optionally "next in a series I'm reading".
- **Match levels:**
  - **Book match:** this work is on the shelf. Reliable once resolved through Hardcover.
  - **Edition match:** the specific edition you want. Harder from a spine. Use publisher or imprint, format cues (mass market vs. trade size) and, for covers facing out, cover comparison with the edition's Hardcover cover image. Show this as "Likely your edition" or "Different edition" rather than claiming certainty.
- **UI:** wishlist hits come first, with a pulsing outline on the photo and plain-language directions ("Top shelf, 3rd from the left"). Tap through to the book and mark it owned with the existing copy and edition flows.
- **Later:** a "Find a book" live camera mode with a target list. Point the camera along a shelf and it alerts on a match. This needs a different approach (on-device Vision on video frames, then a PCC check on the hit), so it's not in v1.

## Phases

| Phase | Scope | Exit check |
|---|---|---|
| 0. Spike (1–2 days) | iOS 27 SDK build; PCC availability and quota behavior on device; send 10–15 real shelf photos to PCC and compare with Vision OCR | Spine match rate and position accuracy measured; PCC vs. OCR decision |
| 1. Taste engine | Profile, scoring, embeddings, review traits, SwiftData cache, tests | Held-out test passes (below) |
| 2. Would I like this? | UI, PCC explanation with fallbacks, App Intent, quota UI | On-device demo across PCC, on-device and no-AI paths |
| 3. Shelf scan and wishlist finder | Capture, PCC reading, Vision location, resolve, overlay, ranked list, wishlist hits | Real bookstore test on a physical device |
| 4. Polish | Editable taste summary, "I wouldn't like this" feedback, widgets, live "Find a book" mode | — |

## Validation

- **Held-out test:** hide 20% of the user's rated books, score them, and check that the rank correlates with the actual ratings.
- **Shelf metrics per photo:** spines read, correct Hardcover matches, false matches, and position accuracy.
- **Wishlist test:** plant known wishlist books in test photos and measure recall and false alarms.
- **Hallucination guard:** every displayed book must resolve through Hardcover; cited titles must come from the evidence set.

## Open questions for the spike

- PCC minimum OS and Xcode version, and how the per-user quota behaves in practice: how many shelf scans fit in a day for a free iCloud user?
- How accurate is PCC at reading spine text and giving left-to-right order on a dense shelf?
- How rich is `cached_tags` across a typical library, and is `user_books.review` available through the current queries?
- Hardcover's current rate limit for bursty search.

## What the test photos showed (2026-10-31)

Seven photos from a used bookstore (Christian Kid / Youth, Self Help, Money / Business):

- **Density.** About 50–80 spines per shelf and 150–250 per photo, many leaning or upside down. Searching every spine on Hardcover takes minutes at one request a second.
- **Response:**
  - The model gets a short taste hint with the photo and marks each book's likely interest (high, medium or low). Only the first 45 spines, likeliest first, are searched; "Check More Books" searches the next batch.
  - Wishlist and Want to Read matching happens on the device against every spine, so it never waits for search.
  - The interest mark only orders searches. The score still comes from `TasteScorer`.
- **Section labels** ("Self Help", "Money / Business") are on every shelf. The model reads them, and the results show them.
- **Matching fixes found from transcribing the shelves:**
  - One-word titles ("Leadership") no longer match longer titles that contain them.
  - Spines that print the author where the catalogue title starts ("Made in America / Sam Walton" vs *Sam Walton: Made in America*) now match.
- Two shelves are transcribed by hand in `DustjacketTests/ShelfFixtures.swift`. They are the ground truth for the spike: compare the model's reading of IMG_5490 and IMG_5492 against them.

## Implementation status

| Area | Files | State |
|---|---|---|
| Tag parsing, profile, scoring | `Intelligence/BookTags`, `TasteModels`, `TasteProfileBuilder`, `TasteScorer`, `VectorMath` | Done; tested on Linux |
| Shelf matching, wishlist finder, positions, OCR grouping | `Intelligence/ShelfMatching`, `ShelfResults` | Done; tested on Linux with the photo fixtures |
| Fallback prose, error types | `Intelligence/AIFallbacks` | Done; tested on Linux |
| Model routing, PCC quota, availability | `Intelligence/LanguageModelRouter` | Written, not compiled. Built on WWDC26 session code; check against the shipping SDK |
| Review traits, taste summary, verdict explanation | `Intelligence/TasteNarration`, `AIGenerables` | Written, not compiled |
| Shelf reading (image input), Vision OCR | `Intelligence/ShelfReader` | Written, not compiled. `Attachment(UIImage)` follows WWDC26 session 241 |
| Description embeddings | `Intelligence/TextEmbedding` (`NLEmbedding.sentenceEmbedding`) | Written, not compiled |
| Hardcover reads | `Services/HardcoverService+Taste` (`TasteDataSource`) | Written, not compiled. `cached_tags` shape not yet checked live |
| Managers | `Managers/TasteManager`, `ShelfScanManager` | Written, not compiled |
| UI | `WouldILikeThisView`, `ShelfScanView`, `TasteProfileView`, `Components/TasteViews` | Written, not compiled |
| Entry points | Book detail "Would I Like This?", Search "Scan a Shelf" (button and scan menu), You > Your Taste, App Intents (`WouldILikeBookIntent`, `ScanShelfIntent`) | Written, not compiled |

Run the pure tests anywhere with Docker: `scripts/test-engine-linux.sh`.

### On the Mac, in order

1. `xcodegen generate`, then build. Expect a few fixes in the Foundation Models and Vision code, where iOS 27 signatures were taken from session videos.
2. `xcodebuild test` for the `DustjacketTests` target.
3. Live check of `cached_tags` against a real book: does `BookTagsParser` get tags, or does the shape differ?
4. On the iPhone: Your Taste builds a profile; Would I Like This? works with Apple Intelligence on, off, and at quota (Xcode's "Simulate Apple Foundation Models Availability").
5. Spike: scan IMG_5490 and IMG_5492 (or the real shelves), and compare the reading with `ShelfFixtures`.

## Barcode scanner change (same branch)

The barcode scanner read barcodes and all visible text at once, highlighting every line on the back cover. It now reads barcodes only. After 4 seconds without a barcode, or when the user taps "No barcode? Read the ISBN", it also reads printed text, but only inside the on-screen frame. Each new scan starts with barcodes again. `ScannerManagerTests` covers the mode rules. This needs a check on a physical device.

## Watch list: series, brands and authors (2026-10-31)

Patrick asked for shelf scans to spot "anything from the American Girl series", not a specific book. **Series and Authors to Spot** (shelf scan start screen, and You) holds entries like "American Girl" or "Star Trek" (series or brand) or an author. Every scan flags their books, located on the photo, even before or without a Hardcover match. Evidence, strongest first:

1. **Printed on the spine.** The model reports any series, brand or line printed on the spine (`seriesOrBrand`), and code matches it as a whole-word phrase against the entry's name and aliases.
2. **Known title.** Hardcover series attached to the entry are loaded once (`getSeriesVolumes`), and their titles match on the device at similarity 0.9 or higher.
3. **Author**, for author entries. The surname must match, plus the first initial when the spine shows one.
4. **Model judgment.** The LOOK FOR list goes into the prompt, and the model names the entry a book belongs to (`lookFor`). Shown as "Possibly American Girl, check the spine", because it rests on the model alone.

Watch hits are searched on Hardcover first so they get covers. A specific wishlist or Want to Read hit takes priority over a watch hit. Character names alone are not evidence: "Molly" or "Rebecca" appear on many unrelated books.

**Test photos (IMG_5499–5518):** no American Girl book in the eight Pre-Teen / Young Adult photos. The one lookalike, a blue spine reading *Molly's Story* (IMG_5510, bottom shelf), is W. Bruce Cameron's *A Dog's Purpose Puppy Tales* book: his name is on the spine. The matcher correctly does not flag it, since a character name alone is not evidence. The Sci-Fi / Fantasy photos (IMG_5517–5518) are full of Star Trek novels, and the right half of 5517's top shelf is transcribed in `ShelfFixtures.sciFiTopShelf`: the "Star Trek" watch finds all 12 and none of the 7 decoys.

**Unverified:** Hardcover's series search (`search(query_type: "Series")`) document fields. The decoder tolerates missing fields; check one live response.

## Full-resolution reading: tiles and a 48 MP camera (2026-10-31)

The test uploads were 2000×1500 (3 MP); iPhone originals are 12–48 MP. Patrick asked for the most resolution possible.

- **Camera.** `ShelfCameraView` replaces the system picker (12 MP) with an AVFoundation still camera at the sensor's largest size: 48 MP (8064×6048) on iPhones with a 48 MP main camera, otherwise the largest the format supports. It keeps photos level with the horizon (`RotationCoordinator`) and falls back to the system picker if setup fails. The top of the screen shows the size, for example "48 MP". Photos chosen from the library arrive at full resolution too.
- **Full-resolution pipeline.** The upright original is kept at up to 8192 px. OCR runs at up to 6000 px (previously 3000; squares of a 4096 px copy since 2026-12-29, see the end). The screen shows a 2400 px copy; boxes are normalized, so all copies line up.
- **Tiles (Detail: Maximum, the default).** `ShelfTiling` finds each shelf from the spine-text boxes (tall OCR boxes grouped by height), adds a 2% margin above and below, and cuts each shelf left to right into overlapping tiles of at most 2048 px with 260 px of overlap. Each tile goes to the model at native resolution with a "this is one section" instruction. Tiles per photo of four shelves:
  - 3 MP: 4 (one per shelf)
  - 12 MP: 12
  - 24 MP: 16
  - 48 MP: 20

  The cap is 24 per scan; past it, tiles grow and are shrunk when sent. Without clear shelves, it uses a plain grid.
- **Merge.** Books are put in shelf order. Rows come from the shelf bands and positions count left to right across tiles. A book read twice in the overlap is kept once (title similarity of 0.9 or more, within 8 spines of the cut). Two copies side by side within one tile are both kept. Each spine remembers its tile, so the highlight box is only searched for inside that tile.
- **Detail: Standard** sends one 2048 px image in one request, which is lighter on the daily limit.
- **Costs.** One Private Cloud Compute request per tile, run one after another; check how many 48 MP scans fit in a day. Memory peaks around 0.5 GB while a 48 MP photo is prepared. If the quota runs out partway, the scan keeps the tiles already read and the rest fall to the on-device model where available.
- **Tests.** `ShelfTilingTests` covers tile layouts for 3–48 MP, shelf bands from OCR, the overlap merge (built from IMG_2015's shelf), row numbering and the locator staying inside its tile. 63 tests pass on Linux.
- **Spike.** On the Mac, scan your full-size original of IMG_2015 with Maximum and with Standard, and compare how many of the five American Girl spines each finds.

## Add a Shelf: catalogue your own bookshelf (2026-11-01)

The shelf scan has a second purpose, `ShelfScanManager.Purpose.addToLibrary`, opened from Search ("Add a Shelf to Your Copies"), the scan menu and the `AddShelfIntent` App Intent.

- The reading pipeline is the same (OCR, tiled model reading, local and Hardcover matching), but it skips the taste profile, watch list and scoring, and looks up every spine (up to `maxCatalogSearches`, 200) instead of 45.
- For each matched book not already among the user's copies, it loads the book's editions and picks one with `ShelfEditionChooser`: publisher read off the spine (+4), spine format against the edition format (+2 or -1), the reader's language (+2), then popularity. Ebook and audiobook editions are only used when there is nothing else. Rows say why: "Matches the spine", "Best guess" or "Chosen by you".
- Books whose spine read with medium or high confidence are ticked as their edition arrives. The user can change the edition (the existing edition picker), fix a wrong match ("Wrong Book?" searches Hardcover), or look up unidentified spines.
- "Add N Books to Your Copies" marks each ticked edition owned through `LibraryManager.setEditionOwned`, so it goes through the sync queue and works offline, like the barcode scanner's batch mode.
- Cost: one Hardcover request per spine searched plus one per book for its editions, under the shared rate limiter (about one a second), so a 60-book shelf takes about two minutes after the reading.

## Scans that are never lost, and show books as they go (2026-12-29)

A scan on a real shelf ran until the phone locked, and started over with nothing kept. Nothing was on disk: closing the app mid-scan lost everything, and leaving the screen (even to open a found book) cancelled it.

- **Saved as it goes.** `ShelfScanStore` keeps the last scan of each kind, with its photo, in Application Support per account. It is saved after the text is found, after each section and after each lookup. Not backed up; removed at sign-out. `ShelfScanRecord` is what's saved.
- **Carries on.** A scan that was on screen when the app closed opens again at launch (within 12 hours) and reads only the sections it hasn't. One the user closed is offered on the start screen. In the background the scan uses the time the system gives (about 30 seconds), then waits. A request that fails in the background doesn't count against its section.
- **Not in a loop.** A scan opens by itself only once without getting further (`ShelfScanRecord.reopens`); after that the start screen offers it. A finished section counts as further, and so does a lookup once the reading is over. A scan that finds no titles is forgotten.
- **Screen.** Kept awake only while a scan is working in the foreground.
- **Text first.** `SpineTextRecognizer` reads the photo at 4096 px in overlapping 1024 px squares, turned both ways, instead of whole. `SpineText` groups the lines into spines by their direction, so leaning books stay apart. Wishlist, Want to Read and watch-list finds show from this, before any model answers. The shelves (`shelfBands`) come from it too; read whole, one test photo looked like a single shelf.
- **Books as they're read.** `ShelfAssembler` merges each section as it comes back and keeps ids, matches and rows for spines already shown. "Stop and Keep These Books" ends early; "Keep Scanning" reads the rest.
- **Lookups during the reading.** Hardcover searches run while sections are read, clearest and likeliest first (up to 90 then, 45 once reading is over), instead of afterwards. `ShelfLookupCache` keeps answers for 30 days.
- **Less to send and to wait for.** Sections cover only the part of a shelf with books, and a section of one shelf asks the model for fewer fields per book (`SectionSpineOutput`).
- **Each book once.** A spine read in two sections, or across two shelf bands (a neighboring bookcase's shelves sit at other heights), is kept once by its place on the photo. Lists show a book once however many copies are on the shelf.

Measured in the simulator on two real shelves (24 MP originals), against titles listed by hand, with a stand-in for Hardcover and text recognition only. "Before" is build 89's code:

| | Shelf A, 125 titles | Shelf B, 139 titles |
|---|---|---|
| Books found | 3, now 28 | 0, now 26 |
| Wishlist books found | 1 of 3, now 3 of 3 | 0 of 4, now 4 of 4 |
| Sections to read, 24 MP | 16, now 12 | 16, now 13 |
| Sections to read, 48 MP | 20, now 17 | 20, now 16 |

Wishlist books show as soon as the text is found, before any section is read. Enlarging the same photos to 48 MP didn't help text recognition, which reads every photo at 4096 px. Private Cloud Compute doesn't work in the simulator, so its speed, its accuracy, and whether real 48 MP detail helps it still need an iPhone.

## The fast store scan (2026-12-29)

This replaces the store-shelf parts of "Feature 2" and of the sections above. A scan has to finish in seconds.

- The photo is read on the phone with text recognition only, then matched against the user's books, wishlist, Want to Read and watch list. No network request is made.
- One shelf is read at a time. The camera has a guide for one shelf and cuts the photo to it. In other photos the shelf nearest the middle is read first, and the rest are offered.
- Every other spine is listed as it was read. Tapping one looks up that one on Hardcover.
- Reading with Apple's models is off (`ShelfScanReader.readsWithModels`). No part of a photo leaves the phone. `testNoScanSendsThePhotoAnywhere` guards this.
- Add a Shelf reads the same way, then looks every spine up on Hardcover, about one a second.
