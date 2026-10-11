# Dustjacket modernization: instruction set

Branch: `modernize/hardcover-native`. Written 2026-10-10 from a full audit of the app at commit `1980609`.

## Product goal

Dustjacket is a native iPhone companion for Hardcover, focused on **your book collection**:

1. Sync with Hardcover so there is an online record of which books you own, **which edition and format**, and what you still want, whether that's a book you don't have or a specific edition you don't have.
2. Track reading progress correctly.
3. Look and feel 100% native on iOS 26, like a first-party Hardcover app, with a very smooth UX.
4. Feel like an app made for keeping up with your collection and finding books, the way Hardcover is designed.

dustjacketapp.com is a promotional site only. The app reads and writes the signed-in user's own data with their own token.

## Ground rules for every agent

- **Never call the live Hardcover API**, and never read the Keychain or any real token. Verify only with unit tests (mock service) and simulator builds.
- **API reference.** Use `docs/reference/hardcover-schema.graphql` as the authority for every query and mutation. Grep it before writing GraphQL. Do not invent fields.
- **Build and test commands.** After editing `project.yml`, run `xcodegen generate`.
  - Build: `xcodebuild -project Dustjacket.xcodeproj -scheme Dustjacket -destination 'platform=iOS Simulator,name=iPhone 17' build`
  - Test: the same command with `test` instead of `build`.
- **A stage is done only when** the build succeeds and all tests pass.
- **Commits.**
  - Stage explicit paths only (`Dustjacket DustjacketTests project.yml Dustjacket.xcodeproj docs` plus any new target directories).
  - **Never stage `AGENTS.md`.** It holds the user's own uncommitted edit.
  - Never `git add -A`, push, rebase, or reset.
  - Message format is a short imperative subject (e.g. `Ownership: use Hardcover native owned editions`), followed by a blank line and `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.
- **Code style.**
  - Follow `AGENTS.md`: Swift 6, 4-space indent, `// MARK:`, thin views, logic in Services, Managers and Persistence.
  - Prefer the Observation framework (`@Observable`) for new or rewritten managers.
  - No `print` debugging. Use `os.Logger` with a `com.campanale.dustjacket` subsystem, and only where useful.
- **Destructive actions.** Anything that deletes data on the user's Hardcover account (for example, removing old `[DJ]` lists) must require an explicit in-app confirmation. It must never run automatically.
- **Checklist.** Tick items in the checklist below (`- [x]`) as you complete them, and add a one-line note for anything deferred and why.

## Verified Hardcover API facts (from the schema)

- **`user_books`** fields:
  - Ownership: `owned: Boolean!`, `owned_copies: Int!`.
  - Privacy: `privacy_setting_id` (1 = Public, 2 = Followers, 3 = Private), `private_notes`.
  - Review: `review_slate` (jsonb), `review_raw`, `review_markdown`, `review_has_spoilers`, `reviewed_at`.
  - Dates and counts: `date_added`, `first_started_reading_date`, `last_read_date`, `read_count`.
  - Other: `edition_id`, `reading_journals`, `user_book_reads`.
- **Statuses:** 1 Want to Read, 2 Currently Reading, 3 Read, **4 Paused**, 5 Did Not Finish, **6 Ignored**.
- **`edition_owned(id: Int!): ListBookIdType`** marks an **edition** as owned. Hardcover keeps a per-user list named **"Owned"** (slug `owned`), described as "Any editions of books you've marked as 'owned' will show up in this list". Its `list_books` rows carry `edition_id`.
  - To un-own, call `delete_list_book(id:)` on the matching Owned-list row.
  - Treat `edition_owned` as possibly a toggle. Check the current local state before calling it, and never call it for an edition that is already owned.
- **`list_books`** has `edition_id`, `date_added`, `position` and `reason`.
  - `insert_list_book(object: ListBookInput!)` takes `{book_id!, list_id!, edition_id, position}`.
  - `delete_list_book(id: Int!)`.
- **Lists:**
  - `insert_list(object: ListInput!)` takes `{name, description, privacy_setting_id, ranked, default_view, featured_profile, url}`.
  - `update_list(id:, object:)`.
- **Reads:**
  - `insert_user_book_read(user_book_id: Int!, user_book_read: DatesReadInput!)`
  - `update_user_book_read(id: Int!, object: DatesReadInput!)`
  - `delete_user_book_read(id: Int!)`
  - **`DatesReadInput` = `{action, edition_id, finished_at: date, id, progress_pages, progress_seconds, reading_format_id, started_at: date}`.** It has **no `progress` (percent) field**. The current code sends `progress: $percent`, which is invalid. Convert a percentage to pages, or to seconds for audio, using the edition's `pages` or `audio_seconds`.
- **Book records:**
  - `insert_user_book(object: UserBookCreateInput!)` and `update_user_book(id:, object: UserBookUpdateInput!)` accept `edition_id, privacy_setting_id, private_notes, rating, review_slate, review_has_spoilers, status_id`, dates, and more.
  - Both return `UserBookIdType`. Check the schema for the exact return fields.
- **`editions`** has `audio_seconds`, `edition_format`, `physical_format`, `reading_format_id`, `release_date`, `publisher`, `isbn_13`/`isbn_10` (verify the exact names in the schema), `pages`, `image`, `users_count`, `language`.
- **Authentication:** personal access token sent as a Bearer header. Hardcover's docs offer a **PAT Link Builder** that opens the new-token form with scopes pre-filled. Needed scopes include `write:library`.

## Target design

### Data model

- **Library** = the user's `user_books`, fully paginated. Load everything, not just the first 50, and cache it in SwiftData. Unique keys must upsert, not duplicate.
- **Ownership** = native Hardcover owned editions from the Owned list's `list_books` (`book_id`, `edition_id`, `list_book id`).
  - A book can have several owned editions, for example a hardback and a Kindle edition.
  - Format comes from the edition's `edition_format`, `physical_format` and `reading_format_id`.
  - Expose `ownedEditions(for bookId)`.
- **Wanted:**
  - (a) **The book:** Want to Read status (1).
  - (b) **A specific edition you don't own:** a private list named **"Dustjacket Wishlist"** (privacy 3), with each entry carrying `edition_id`. Create it lazily the first time it's needed. Find it by name, then cache its id.
- **Remove all of the old 8-list mapping,** including the setup wizard, `ListMapping` and `DJList`, and replace it with a one-time **migration**:
  - Find any lists named `[DJ] Owned · <Format>` or `[DJ] Want · <Format>`.
  - **Owned · X:** if the user_book's `edition_id` matches format X, mark that edition owned. Otherwise, find the book's most popular edition of format X (by `users_count`) and mark it owned.
  - **Want · X:** add the most popular edition of format X to the Wishlist list. If the book has no user_book, also set Want to Read.
  - Show a preview of what will change and run only after the user confirms. Report progress and failures.
  - Afterwards, offer **"Delete old [DJ] lists"** behind a destructive confirmation.
  - Present the migration from Settings, and as a one-time prompt when `[DJ]` lists are detected.
- **Reading progress:**
  - **Hardcover manages reads itself** when the status changes (verified live 2026-10-11, `docs/LIVE_RESULTS.md`). The app sends the status only and adopts the read Hardcover creates. This replaces the original plan below, which had the app insert and finish reads.
  - **New read:** starting a book (status → 2) makes Hardcover open a read (`started_at = today`). The app never inserts one.
  - **Progress update:** updating progress **updates the open read** (`update_user_book_read`) and never inserts a new one each time.
  - **Finishing:** sets status 3. Hardcover sets `finished_at = today` and the full page count on the open read. The app never writes `finished_at`.
  - **Re-reading:** status 3 → 2 makes Hardcover open a new read.
  - Support editing and deleting past reads (dates and progress) in a read-history view.
  - Percentages convert to pages or seconds. Audiobooks use `audio_seconds` for totals and progress bars.
- **Statuses:** support all of 1, 2, 3, 4, 5 and 6.
- **Reviews and journals:**
  - Load the existing review (`review_raw`/`review_markdown`, falling back to `review_slate`) and the existing journal entries before showing editors, so existing text is never overwritten blindly.
  - Build `review_slate` JSON properly with `JSONSerialization` or `Codable`, and pass it as a GraphQL variable instead of string-escaping it.
- **Other book fields:** private notes, per-book privacy, and owned copies, where the schema allows.

### Offline queue and sync

- **Server ID write-back.**
  - After `insert_user_book` succeeds, write the new `userBookId` back to the in-memory library and the cache before any dependent mutation runs.
  - Dependent mutations (progress, rating, review) queued before the id existed must resolve it: store `bookId` and look up `userBookId` at execution time.
  - Do the same for `list_book` ids returned by `edition_owned` and `insert_list_book`.
- **Coalesce and cancel.**
  - Removing something that hasn't synced yet cancels the pending add instead of being dropped.
  - Consecutive progress updates for the same book collapse into one.
- **Failures.**
  - Failed mutations stay visible: a sync status indicator, and a list in Settings with Retry and Discard.
  - Distinguish permanent errors (4xx or GraphQL validation) from transient ones, and only retry transient ones.
- **Refresh.** Pull-to-refresh, refresh on foreground (throttled), and refresh after the queue drains.

### UI and UX (iOS 26, native)

- **Platform.** Raise the minimum deployment target to iOS 26.0, and adopt Liquid Glass through system components: `TabView` with the `Tab` API, toolbars, `.glassEffect`/`.buttonStyle(.glass)` only on floating controls. Delete the placeholder `GlassModifiers`.
- **Appearance.** Remove the forced `.preferredColorScheme(.dark)` and follow the system appearance. Keep a restrained accent colour in the asset catalog. Content uses semantic system colours. Serif titles are fine for book titles only.
- **Tabs:**
  - **Home**
    - Reading Now: a large card per current book with a one-tap "Update progress".
    - Then Paused, Recently Added, Want to Read, and this year's goal progress.
  - **Library**
    - Native collection browsing with grid and list views.
    - Segments (system Picker): Owned, Wishlist, All books by status.
    - Filters (system `Menu`): format, status, series.
    - Sort by title, author, date added, rating and series.
    - `.searchable` filtering inside the library, section index or grouping.
    - Context menus and swipe actions: change status, mark owned, add to wishlist.
    - Series view: owned, read and missing volumes in a series.
  - **Search** (`Tab(role: .search)`)
    - Hardcover search with a prominent **scan button**. The scanner opens full-screen from Search; it is no longer its own tab.
    - Recent searches, and ISBN typed directly.
  - **You**
    - Profile header, stats (real ones: books read this year, pages, owned count by format, read count by status) using Swift Charts.
    - Goals, Lists (tappable, browsable), Activity (relative dates), and Settings.
    - Remove the stub Social screen, or merge its counts into the profile header.
- **Book detail** (top to bottom):
  - Header: cover, title, author, series link, rating summary.
  - Primary status control: a native `Menu` or button showing the current status, covering all 6 statuses plus "Remove".
  - **Your copies:** the owned editions as rows (cover thumbnail, format, publisher or year), with "Add a copy you own" (edition picker filtered by format) and "Want a specific edition".
  - **Progress card** while reading, plus a read history link.
  - Rating (half stars), review (loaded), journal (loaded), private notes, book description, and edition details.
  - "View on Hardcover" in the toolbar `ShareLink` or `Menu`.
- **Progress sheet:**
  - Detents at `.medium`.
  - Pages, percent, or time for audio. Percent converts to pages or seconds before saving.
  - Shows a total when known.
  - "Mark as finished" sets `finished_at`.
  - Haptics on save.
- **Scanner:**
  - The scan result is a **sheet** (`.presentationDetents([.medium, .large])`), not a fake page with a hand-made back button.
  - Show the scanned **edition** (format detected from the edition), with one primary "I own this edition" button and a secondary "Want this edition".
  - If the book is already in the library, show its status and copies.
  - **Batch scan mode:** continuous scanning that adds owned editions to a running tray, with undo per item and haptic plus sound feedback per scan.
- **Explore:** keep trending, fix "Popular Lists" (it currently shows the user's own lists, including `[DJ]` lists). Either query real popular or featured public lists (`lists` where `featured: true`, ordered by `followers_count`, or similar per schema), or remove the section. Lists must be tappable into a list detail view. Explore can live as a section on Home or within Search's empty state, rather than as its own tab.
- **Sign-in:** explain where to get a token, include a button that opens Hardcover's token page (use the PAT Link Builder URL format from Hardcover docs if determinable, otherwise `https://hardcover.app/account/api`), offer paste from the clipboard, and validate the token.
- **Polish:**
  - Haptics (`.sensoryFeedback`), context menus, and swipe actions.
  - Accessibility: Dynamic Type, VoiceOver labels on covers, stars and buttons, and no fixed-width text containers that clip.
  - Proper empty, loading and error states (`ContentUnavailableView`), with relative dates (`Text(date, style: .relative)` or `.formatted`).
  - Images: cached image loading. A small `ImageCache`/`URLCache` configuration is fine; no third-party packages.
- **Sign-out** must call `SessionCleanup.signOut` everywhere. The avatar menu currently only deletes the token.

### System integration

- **Widget extension (WidgetKit):**
  - Currently Reading (small and medium) with progress.
  - Lock Screen accessory widget for the current book's progress.
  - Data is shared through an App Group (`group.com.campanale.dustjacket`), with snapshot data written by the app. Add the target to `project.yml`.
- **App Intents:**
  - `UpdateProgressIntent` (book entity plus page), `MarkAsFinishedIntent`, `OpenBookIntent`, `ScanBookIntent` (opens the scanner).
  - `AppEntity`/`EntityQuery` for library books, App Shortcuts phrases, and Spotlight indexing of library books via `IndexedEntity` or Core Spotlight.
- **Live Activity:** optional. Only add it if time allows and it adds value; otherwise note it as deferred.

### Engineering hygiene

- Fix the test target (`TestHardcoverService` doesn't conform to `HardcoverServiceProtocol`) and keep tests green throughout.
- Add tests for:
  - Ownership mapping and migration planning.
  - The progress read lifecycle, including percent-to-pages conversion.
  - Queue coalescing and id write-back.
  - Review slate building.
  - Status mapping.
- Remove dead code: `DJList`, `ListMapping`, the wizard, `GlassModifiers`, and the unused `Color(hex:)` if unused.
- Update `README.md` to describe the native ownership model and the new features. No marketing claims about features that don't exist.

## Checklist

### Stage 0: Foundation
- [x] Test target compiles; all tests pass
- [x] Remove `print` debugging
- [x] iOS 26.0 deployment target; regenerate the project

Stage 0 notes:
- Test double now implements the full `HardcoverServiceProtocol`. Two stale scanner tests were fixed: a failed lookup yields `.missingImport` (not `.notFound`), and the tests wire the mock into `EditionImportManager.shared`.
- Debug `print` calls removed. Decoding and mutation failures now log through `os.Logger` (`Dustjacket/Services/AppLogger.swift`). Raw response JSON is no longer logged.
- Removed the deprecated `UIRequiresFullScreen` key, which iOS 26 ignores.
- Deferred to Stage 2: `ScannerManager.init` discards the injected service and uses `EditionImportManager.shared`. This works in the app because `ContentView` configures the shared manager.

### Stage 1: API layer
- [x] Owned list fetch + `edition_owned` + un-own via `delete_list_book`
- [x] Wishlist list (private, lazy) with `edition_id`
- [x] Read lifecycle: insert, update, finish, delete with `DatesReadInput`; no `progress` field
- [x] All statuses 1–6
- [x] Fetch review text, journal entries, private notes, privacy, owned copies, `audio_seconds`
- [x] Review slate via variables / proper JSON
- [x] Full library pagination
- [x] Popular or featured public lists query, plus list detail query
- [x] Mock service and tests updated

Stage 1 notes:
- `review_markdown` does not exist in `hardcover-schema.graphql` (`grep` finds no match). Review text is read from `review_raw`, then falls back to the text of `review_slate`.
- Fixed request bugs found while converting to variables: `insert_goal` lacked the required `conditions` input, `insert_reading_journal` lacked the required `tags` input, and the review save decoded a partial `user_book` into the full model.
- Percent progress no longer reaches the API. `BookDetailView` converts it to pages with `ReadProgress` before queueing. Audiobook percent progress (seconds) is not wired yet and is deferred to Stage 3.
- `DatesReadInput.action` is not set. The schema does not document its values.
- The wishlist list id is cached in memory per service instance only.
- `insert_user_book_read` still inserts a new read on every progress update. Stage 2 must update the open read instead.
- `edition_owned` may act as a toggle. Verify it live (see "Needs the user").
- `getUserLists` is kept for the `[DJ]` migration and returns each row's `edition_id` and edition format.

### Stage 2: Managers, sync, migration
- [x] Ownership/wishlist state in LibraryManager (per edition)
- [x] Queue: id write-back, deferred id resolution, coalescing, cancel-on-undo, permanent vs transient errors
- [x] Failed-mutation surface (state for UI)
- [x] `[DJ]` list migration planner + executor + optional destructive cleanup
- [x] Wizard, `ListMapping`, `DJList` removed
- [x] Cache upserts, no duplicates; full library load
- [x] Tests

Stage 2 notes:
- Ownership and wishlist are per edition. `LibraryManager` holds `EditionListEntry` rows from the native Owned list (`fetchOwnedListEntries`) and the private wishlist (found by name in `getUserLists`). Both are cached in `CachedListEdition`, keyed per kind, book and edition, so repeated loads upsert.
- Queue (`MutationQueue`): dependent writes carry `bookId` and resolve `userBookId`, `openReadId` and `listBookId` when they run. Successful inserts write the server id back to `LibraryManager`. Consecutive `update_user_book_read` writes for one book merge. Removing an add that has not started cancels it and sends nothing. Permanent errors (GraphQL errors, 4xx, `noData`, decoding) fail once. Transient errors (network, 408/429/5xx) stop the queue and retry up to `MutationQueue.maxTransientAttempts`. Interrupted `processing` rows return to `pending` at launch.
- Failed writes: `SyncManager.failedMutations`, `retryFailed(id:)`, `discardFailed(id:)`. Settings lists them with Retry and Discard. Stage 3 owns the final layout.
- Reading lifecycle: `ReadLifecyclePlanner` (pure) and `ReadingProgressManager` (applies the plan through the queue). Start opens a read only if none is open. Progress updates the open read. Finish sets `finished_at` and status 3. Re-reading after finishing opens a new read. Percentages convert to pages, or to `audio_seconds` for audiobooks. A percentage with no total is rejected with an alert, not queued.
- Migration: `DJListMigrationPlanner` (pure) and `DJListMigrationManager`. The preview reads the lists and editions and changes nothing. Running requires the preview and a confirmation. Each step runs on its own and failures are reported. Deleting `[DJ]` lists needs a finished migration in this session plus a destructive confirmation. Settings > Migrate [DJ] Lists hosts the flow for now. Stage 3 can rehome it.
- `edition_owned` may act as a toggle. The code never calls it for an edition it already knows is owned, and the queue never runs it twice for a `listBookId` it knows. A retry after an ambiguous network failure could still toggle the server twice. Verify this with a live token (see "Needs the user").

Stage 2 deferred:
- The one-time prompt when `[DJ]` lists are detected is not shown yet. Settings shows the count only. Stage 3 adds the prompt.
- `FormatCollectionView` can add a format only when the book's selected edition has it. Choosing other editions moves to the Stage 3 book detail UI.
- The migration runs direct service calls. It is not queued, so its failures show on the migration screen, not in the failed-writes list.
- Legacy queued writes (`insert_list_book` and listId-based `delete_list_book`) still execute, so older queues drain.
- The wishlist is found by name on every full load, through `getUserLists`. Caching its list id across launches could be a later optimisation.

### Stage 3: UI
- [x] App shell: Tab API, 4 tabs (Home, Library, Search role, You), system appearance, accent in asset catalog, sign-in with token help and paste, sign-out via `SessionCleanup` everywhere
- [x] Home (Reading Now with one-tap progress, Paused, Recently Added, Want to Read, goals)
- [x] Library (Owned / Wishlist / All segments, format, status and series filters, sort, search, grid and list, context menus, swipe actions, series view with owned, read and missing volumes)
- [x] Search + scanner + scan result sheet + batch scan (Stage 3b)
- [x] Book detail + copies + status menu + progress sheet + read history + review/journal/notes (Stage 3b)
- [x] You: profile, stats (Charts), goals, lists + list detail, activity, settings (sync status, failed mutations, migration) (Stage 3c)
- [x] Explore fixed/relocated (Stage 3c; Discover sections in Search's browse state, featured and popular public lists, trending, your own lists excluded)
- [ ] Accessibility, haptics, empty states, image caching (Stage 3a covers Home, Library, sign-in and the cover cache; Stage 3c adds labels, relative dates and empty states on the You, Search and list screens)
  - Deferred: Dynamic Type, VoiceOver and layout passes on device have not been run. See the Stage 3c notes.

Stage 3a notes:
- Liquid Glass is applied with `.buttonStyle(.glass)` only on the Reading Now progress button. The tab bar and toolbars use the system glass. `GlassModifiers` is deleted.
- The app follows the system appearance. `.preferredColorScheme(.dark)` and the hard-coded palette are removed. `Color(hex:)` was unused and is removed.
- Sign-in uses `PasteButton`, which reads the clipboard without the paste prompt. It strips a copied "Bearer " prefix and rejects tokens with whitespace. The token page URL is `https://hardcover.app/account/api`. Not verified live, so check it on device.
- `SessionCleanup.signOut` also deletes the token and clears `isLoggedIn`. It is the only sign-out path.
- The one-time `[DJ]` prompt appears once per account (keyed by user id) when old lists are found. The migration screen now lives under You > Migrate [DJ] Lists. Deleting old lists still needs the migration to finish and a destructive confirmation.
- "Date Added" sorting uses the user_book id, since Hardcover creates ids in order. This is an approximation.
- Series "missing volumes" come from `book_series` filtered by `series_id`. This needs a live check. The series catalogue is loaded from the server, and the view falls back to library volumes offline.
- Cover images use `AsyncImage` with a 50 MB memory and 200 MB disk `URLCache` set in `Dustjacket/Services/AppEnvironment.swift` (not `DustjacketApp`). No third-party package.
- Tests added: `LibraryQueryTests` (search, filters, sorts, status and series grouping) and `TokenInputTests`. Full suite: 92 tests, 0 failures.
- Not verified: visual layout on device or simulator, VoiceOver and Dynamic Type passes, and the live API.

Stage 3b notes:
- Book detail is a `List`. `BookDetailModel` loads the user's book (`fetchUserBookDetail`), the synopsis (`getBookDescription`, new) and the reads, journal, review and private notes before any editor opens. Review and journal editors stay disabled until that load finishes, so existing text is never overwritten blindly.
- Status uses a `Menu` with a picker for all six statuses and "Remove from Library" behind a confirmation. Start, finish and progress still go through `BookActions` and `ReadingProgressManager`.
- Copies: `ownedEditions` and `wishedEditions` are listed with swipe-to-remove. "Add a Copy You Own" and "Want a Specific Edition" open `EditionPickerSheet`, which has a format filter and marks editions already owned or wanted. Owned and wanted changes go through the queue.
- Rating is a half-star control (`HalfStarRatingView`, snapping in `HalfStarRating`). It is queued through `SyncManager`.
- Progress sheet: medium and large detents. It offers only units the book supports (percent only with a known total). Haptics fire on save. The total is shown when known. "Mark as Finished" goes through the lifecycle.
- Read history (`ReadHistoryView`): edit dates and progress, or delete a past read after confirmation. Edits go straight to Hardcover, not the queue, so failures show in an alert.
- Search: browse view with a prominent scan button, recent searches (`RecentSearches`, UserDefaults, and only queries that returned results) and the existing ISBN and missing-import flows. The scanner opens full screen from Search.
- Scan result is a sheet with `.medium` and `.large` detents. It shows the edition, the library status and copy count if the book is already in the library, and primary "I Own This Edition" and secondary "Want This Edition" actions.
- Batch scan: a toggle in the scanner toolbar. Each new owned edition is added to a tray with per-item undo (a queued add is cancelled, not sent). Haptics come from `.sensoryFeedback`, plus system sound 1057. Batch mode does not restart the camera between scans.
- Removed: `StarRatingView`, `StatusPickerView`, `FormatCollectionView`.
- Tests: `BookDetailSupportTests` (13 tests) cover recent searches, half-star rounding and accessibility steps, date parsing and search-result mapping. Full suite: 105 tests, 0 failures.

Stage 3b deferred (not done, and why):
- You tab (profile header, Charts stats, goals, browsable lists, activity, and a settings page with the sync status list) is not started in this stage. Settings still shows the migration entry and the failed-writes list as before.
- Explore is not relocated or fixed. It still uses the old `getUserLists` popular query, and its lists are not yet tappable into a detail view. It is not in Search's empty state either.
- Rating summary (Hardcover's community rating) is not shown. The header shows the title, author and series only. Resolved in Stage 5a.
- Private notes and visibility are saved directly, not queued. A failure shows an alert, not the failed-writes list.
- Past reads can be edited and deleted, but not added.
- Audiobook copies added from the edition picker show no length until the owned list reloads, because `Edition` has no `audio_seconds`.
- Batch-add sound (system sound 1057), the camera flow and the scanner overlays need a physical-device check.
- The `edition_owned` toggle behaviour is still unverified against a live token (see "Needs the user").

Stage 3c notes:
- You tab: profile header (username, books, followers, following), Reading (Stats, Goals, Activity), Collection (Lists, and Migrate [DJ] Lists only when old lists are found), Settings and the Hardcover profile link. The stub `ProfileManager` and `UserProfile` are deleted. No Social screen existed in the code, so there was nothing to remove.
- Stats (`StatsView`, Swift Charts): tiles for books finished this year, pages finished and owned copies. Charts for finishes by month, owned copies by format and books by status. The pure logic is `ReadingStats`, with 5 tests. Finished reads come from the new `getFinishedReads(since:)` (`me.user_books` filtered by `user_book_reads.finished_at`). Pages use the edition's pages, falling back to the book's. This query has not been checked against the live API.
- Lists: `AllListsView` shows your lists (hides legacy `[DJ]` lists). Each list opens `ListDetailView`, which shows its books and opens Book detail. Public lists load through `getPublicListDetail`.
- Explore: `ExploreView` is deleted. `DiscoverSections` sits in Search's browse state and shows Trending, Featured and Popular public lists. Public lists are queried with `getPublicLists`. Lists owned by the signed-in user are excluded, which fixes the bug where your own lists showed as "Popular".
- Trending bug fixed: `books_trending` returns `{ ids, error }` in the schema, not a list of `{ book }`. `getTrendingBooks` now reads the ids and then fetches the books with `books(where: { id: { _in } })`, keeping the trending order. This is a schema-based fix, not verified live.
- Sync: `SyncStatusSection` (pending, failed, Retry, Discard) is used by Settings and the sync sheet. `syncStatusToolbar()` adds a toolbar item to each tab while writes are pending or failed.
- Settings: sync, migration, journal privacy default (`PrivacyDefaults`, used by new journal entries), About (version, website, token page on Hardcover) and Sign Out through `SessionCleanup`.
- Activity: relative dates (`Text(date, style: .relative)`). Event labels now read as sentences.
- Verification: build succeeds and the full suite passes (110 tests, 0 failures). Not verified: the look of the new screens on device or simulator, the live Hardcover queries for finished reads and trending, and VoiceOver and Dynamic Type passes.

### Stage 4: System integration
- [x] Widgets + App Group snapshot
- [x] App Intents + App Shortcuts + Spotlight
- [x] Live Activity (or a deferred note)

Stage 4 notes:
- Widget extension `DustjacketWidgets` (`app-extension`, embedded in the app). Home Screen `CurrentlyReadingWidget` (small and medium) and Lock Screen `ReadingProgressWidget` (circular and rectangular). Both read `WidgetSnapshot` (`Shared/WidgetSnapshot.swift`, compiled into both targets) from `group.com.campanale.dustjacket`.
- The app writes the snapshot from `LibraryManager.books` (`didSet`) through `WidgetSnapshotPublisher`. It writes and reloads timelines only when the snapshot content changes. Sign-out clears it.
- Entitlements live in `Entitlements/`. The simulator build without a team is ad-hoc signed without the App Group entitlement (checked with `codesign`), so `containerURL` is nil there. Widgets show the empty state and snapshot writes are skipped. A signed build is needed to see data in widgets.
- App Intents live in `Dustjacket/Intents/`: `BookEntity` (`AppEntity` and `IndexedEntity`) with `BookEntityQuery`, `UpdateProgressIntent` (page), `MarkAsFinishedIntent`, `OpenBookIntent`, `ScanBookIntent` and `DustjacketShortcuts`.
- Intents use the same managers as the UI (`ReadingProgressManager`, `SyncManager`), so writes are queued when offline. `AppEnvironment` configures the managers when an intent runs with the app closed. Reads come from the SwiftData cache (`LibraryManager.loadCachedLibraryIfNeeded`).
- Intents that open the app use `AppRouter`. ContentView shows the book sheet and the scanner. A Spotlight tap opens the book through `onContinueUserActivity`.
- Spotlight: `SpotlightIndexer` indexes library books and sends only changes. Sign-out removes them.
- Tests: `WidgetSnapshotTests` (6) and `IntentSupportTests` (5), Swift Testing. Simulator build and full test run pass.

Stage 4 deferred (not done, and why):
- Live Activity is deferred. It needs ActivityKit update plumbing and extra signing and entitlement checks, for little value over the Lock Screen widget.
- Widget covers are not done. Covers need an image cache in the App Group. Widget deep links were added in Stage 5a (`dustjacket://book/<id>`, see the Stage 5a notes).
- Not verified: App Group data in widgets on a signed build, widget rendering, Siri and Shortcuts phrases, and Spotlight results. Verify on device with the developer team (see "Needs the user").

### Stage 5: Review and hardening
- [x] Independent review findings fixed (Stage 5a)
- [x] README updated
- [x] Final build + full test pass (iPhone 17 simulator, 123 tests, 0 failures)

Stage 5a notes (independent review, 2026-10-10):
- Every finding was checked against the code first. None were judged wrong, so none are skipped. Each fix is noted below by area.
- Writes (critical): failures are classified as `transient`, `ambiguous`, `permanent` or `unauthorized` (`MutationQueue.classify(_:mutationType:)`). A timeout or 5xx on a non-idempotent write is `ambiguous`: it is marked failed with "Outcome unknown" and never retried automatically. Rate limits and pre-connection failures stay `transient`. Idempotent writes (`update_user_book`, `update_user_book_read`, `update_user_book_review`, `delete_user_book`, `delete_list_book`) keep retrying. A `processing` row found at launch is replayed only if idempotent, otherwise it is marked failed.
- Server checks before a non-idempotent write: `mark_edition_owned` reads the Owned list first (`serverOwnedListBookId`) and never toggles an owned edition. `insert_wish_edition` checks the wishlist (`serverWishlistRowId`). `insert_user_book` adopts an existing entry (fetched by `fetchUserBookDetail`) and applies the status as an update, which covers the "already exists" case without matching error text. `insert_user_book_read` reuses an open read on the server instead of opening a second one. The migration reads the Owned list once per run before marking editions.
- Rejected token: HTTP 401 and a missing token map to `GraphQLClientError.unauthorized` (`.unauthorized` classification). The queue pauses, keeps the rows pending, and Sync shows a "sign in again" message (`SyncManager.isPausedForAuthorization`).
- Migration (critical, major): `DJListMigrationManager.deleteLegacyLists` requires `canDeleteLegacyLists`, which needs a finished run with no failures (or a preview with nothing left to do) and at least one legacy list. A failed list read surfaces as `detectionError` and no longer looks like "no lists". The view offers Try Again.
- Reading lifecycle: `ReadLifecyclePlanner.finish` returns no change when the book is already Read with no open read, so repeated "Read" taps add no finished read. Tests cover this.
- Open read: the library query selects the open read directly (`open_reads: user_book_reads(where: { finished_at: { _is_null: true } }, limit: 1)`). `Book(from:)` uses it, so an older open read is still found when a newer read is finished.
- Reviews: `ReviewSlate.reviewText` prefers a present `review_slate` (including an empty one, so a cleared review stays cleared) and falls back to `review_raw` only when there is no slate. The optimistic local write sets `review_slate`. A review still queued offline is shown again after a detail reload.
- Library reloads keep queued status, rating, progress and open-read edits (`applyServerState` overlay).
- Wishlist: fetched with paging (`fetchWishlistEntries`) rather than through `getUserLists`, and matched only by the private list (`privacy_setting_id = 3`) in `findOrCreateWishlistListId`.
- Sign-out also clears pending scan imports (`PendingEditionImportRecord`) and recent searches.
- Migration prompt: keyed by the resolved account id (`.task(id:)`), never `0`. The prompt is recorded for the account that was shown.
- Library: the All segment includes list-only books and applies the format per edition (`LibraryManager.allBooks(format:)`). Swipe labels state the action ("Mark Owned", "Remove Owned", "Add to Wishlist", "Remove from Wishlist"). The leading swipe adds "Mark as Read".
- Navigation: `GoalsView` no longer wraps itself in a `NavigationStack`. Each stack root registers `Book` once (Home, Library, Search, You and the book sheet). Pushed views (Series, List detail) no longer register it.
- Sheets: the book sheet shows "Book Not in Your Library" with Done when the book is missing, so it is never blank.
- Read history: after a delete, the open-read id is cleared at once (`applyReadDeleted`), and the library reloads after each edit or delete.
- Copies: removing an owned or wanted copy asks for confirmation first (it changes the Hardcover list).
- Rating summary: `books.rating` and `books.ratings_count` (schema-verified) are fetched with the synopsis (`getBookSynopsis`) and shown in the detail header with VoiceOver text.
- Accessibility: the sync failure rows keep Retry and Discard as separate VoiceOver elements.
- Half-star tap targets are 44 pt. Scanner overlays use `.glassEffect` in place of material backgrounds. Verify both on a device.
- Widgets: the widget snapshot is encoded and written on a serial background queue, and timelines reload on the main actor. Lock Screen gauge and progress use `.widgetAccentable()`. Deep links: `dustjacket://book/<id>` (`Shared/DeepLink.swift`), with URL types in `Dustjacket/Info.plist`. The app opens the book in `ContentView.onOpenURL`. Rows in the Home Screen widget are links, and the small widget uses `widgetURL`.
- Smaller fixes: `currentlyReading()` uses `ReadLifecyclePlanner.currentlyReadingStatusId`. `SeriesListView` groups in state, not in `body`. The `LibraryView` All segment also gets the per-edition format.
- Docs: README rewritten for the native ownership model, iOS 26, the migration, widgets, Shortcuts and Spotlight. The stale screenshots section was removed because it showed the old 8-list UI. Stage 3a's cache note was corrected.

Stage 5a deferred (not done, and why):
- Review text on the server: the field Hardcover shows after a slate save is not verified on a live account (no live calls allowed for agents). The code prefers the slate, so it works either way.
- Read history edits and deletes still go straight to Hardcover, not through the queue. The local state is now updated at once, so the queue cannot target a deleted read. A failure is shown in an alert. Moving them into the queue is deferred.
- Private notes are saved directly, as before.
- `LibraryView` and `BookDetailView` still filter in `body`. At typical library sizes the cost is linear and small. Moving it into a model should follow an Instruments trace on a device (swiftui-performance-audit), not a guess.
- `WidgetSnapshot` writes are still whole-file. The file is small, so this is acceptable.
- Scanner overlays, the widget link appearance and the half-star targets need a physical-device check. Accessibility and Dynamic Type passes are still open (Stage 3 item).
- The URL type is confirmed in the built app's Info.plist (merged with the generated keys). It has not been opened from a widget on a signed device.

Stage 5b notes (final hardening, 2026-10-10):
- Clean `xcodegen generate` (no diff to the project) and a full `xcodebuild test` on iPhone 17 simulator: build succeeded, 123 tests, 0 failures.
- No `print(` or `debugPrint`/`dump` calls remain in `Dustjacket/`, `DustjacketTests/`, `Shared/` or `DustjacketWidgets/`. Logging goes through `os.Logger`.
- No references to removed types (`DJList`, `ListMapping`, `ListSetupManager`, `GlassModifiers`, `StarRatingView`, `StatusPickerView`, `FormatCollectionView`, `ExploreView`, `ProfileManager`, `UserProfile`, `Color(hex:)`, the wizard). `LegacyDJList` and `LegacyListMigrationView` are current migration types, not the removed ones.
- README corrected for accuracy: token sign-in is described as save, then validate, then remove on failure. The copy row lists page count. The false claim that the app and website "agree" is removed. Services and widget/Spotlight publishing are described correctly. The website is described as promotional only, which matches the product goal.
- Checklist: one line added for this stage. Accessibility and Dynamic Type stay open (Stage 3, not run on a device).

Stage 5b deferred (not done, and why):
- Live Activity, Siri and Shortcuts phrase recognition, Spotlight results, widget data, and the physical-device scanner. These need a signed build and a device. Agents cannot verify them.
- Live API behaviour of every query and mutation listed under "Needs the user". No live calls were made.

### Stage 5c: Senior review (sync, ownership, writes)
- [x] Review findings fixed (sync queue, write paths and schema, ownership migration, reading lifecycle, app stability)
- [x] Every remaining direct Hardcover write moved into the offline queue (notes, visibility, read-history edits, deletes and past reads, goals), except the `[DJ]` migration and ISBN import submission (see below)
- [x] Full build + test pass (iPhone 17 simulator, 179 tests, 0 failures)

Stage 5c notes (2026-10-10):
- Queue drain: runs in a task the queue owns, so a cancelled caller (pull to refresh, a view going away, an intent timing out) cannot interrupt a write or mark rows failed. A drain asked for while one runs waits for it and runs again, so writes queued during the post-drain reload are not stranded.
- Offline: `processQueue` does nothing offline (`NetworkMonitor`, replaceable as `connectivityCheck` in tests). Pre-connection URL errors and `CancellationError` are a new `.notSent` kind: the row goes back to pending, no attempt is counted, and the queue stops. Rate limits and 5xx on replay-safe writes are counted and retried with backoff (2, 4, 8 ... 120 s) by a scheduled retry. User actions (pull to refresh, Retry, reconnect, foreground) skip the wait.
- Replay-safe writes: `insert_user_book`, `mark_edition_owned`, `insert_wish_edition` and opening a read (`insert_user_book_read` with no finish date) check Hardcover first, so a timeout or an interrupted launch retries them instead of failing them. `noData`/`decodingFailed` after sending are `ambiguous` for writes that are not replay-safe.
- Failed parents: a write whose `insert_user_book` (or open-read insert, or edition add, or goal create) has failed stays pending (blocked) instead of failing with an unresolved id, and runs after the parent is retried. Ids also resolve from Hardcover (`fetchUserBookDetail`) when local state has lost them.
- Removing a book: the user_book id is captured when the delete is queued (the view removes the book straight after). An insert that finishes while a delete is queued records its id (`knownUserBookId`) without bringing the book back. Queued edits for the book are dropped. A reload keeps the book hidden until the delete syncs.
- Reload overlay: keyed by book id (it used the user_book id, so queued edits were lost and could cross books). Also keeps a queued edition change and queued read edits. Duplicate server rows (offset paging) are dropped. Reloads coalesce: a refresh during a load waits and loads again, and a snapshot fetched before a queue write-back is discarded and fetched again. `refreshAll()` returns whether the load succeeded.
- Open read across relaunches: `hasOpenRead` asks the queue first (`queuedOpenReadState`). Finishing when Hardcover already has an open read closes it instead of adding a second, finished read.
- Sign-out and sign-in in one process: `SessionCleanup.signOut` calls `AppEnvironment.invalidateManagers()`, so the next sign-in configures the managers again (writes were being dropped), and clears the cached wishlist id. Generation counters in the queue, `LibraryManager`, `GoalManager` and `ActivityManager` stop work from the old session from writing into the new one. `EditionImportManager` is reset too.
- Rejected token: Replace Token (Settings and the Sync sheet) validates a new token with `me`, accepts it only for the signed-in account id (stored as `signedInUserId`; installs without it are asked to confirm the account), saves it and resumes the queue. The banner no longer tells the user to sign out, and the sign-out confirmation states how many unsynced changes it discards. Hasura's `invalid-jwt` error code (HTTP 200) is treated like a 401.
- Newly queued writes: `update_user_book_privacy` (notes and visibility, merged per book), `update_user_book_read_by_id` (read-history edits with explicit nulls, merged per read), `delete_user_book_read` (drops queued edits of that read; a read already gone counts as deleted), past reads (`insert_user_book_read` with `isPastRead`, never merged with the open read), `insert_goal` and `delete_goal` (local negative ids until synced). The review is merged per book too. The detail screen and read history show queued values over the server copy after every reload.
- Detail editors: whole-field editors (review, notes, visibility) need a loaded copy. A failed load no longer enables them with empty text. The last loaded notes, visibility and review are cached in `CachedBook` so they can still be edited offline from a known copy.
- Schema fixes: `delete_list` selects `success` (`ListDeleteType` has no `id`). Goals are deleted with `delete_goals_by_pk` (there is no `delete_goal`). `delete_user_book`, `delete_list_book`, `delete_user_book_read` and `delete_goals_by_pk` accept a null result as already deleted. `insert_goal` throws when no id comes back. `insert_user_book` that returns an id but no `user_book` reads the entry back instead of failing. A rating of 0 is sent as an explicit null (clears the rating); VoiceOver decrement stops at no rating.
- GraphQL client: a JSON null (or scalar) root no longer raises an uncatchable Objective-C exception (`.fragmentsAllowed`); Optional response types decode it as nil.
- Owned and wishlist checks before a write use filtered single-row queries (`ownedListRowId`, `wishlistRowId`) instead of paging the whole list. The wishlist is found by name (a private list wins), so changing its privacy on the website no longer creates a second one, and concurrent creation is shared.
- Migration: setting Want to Read no longer depends on finding an edition. Books with no edition in the list's format are listed as "Cannot be migrated"; deleting the old lists then needs an explicit extra confirmation. Owned · X and Want · X skip a book that already has an owned (or wished) edition in that format. The user's edition format comes from the fetched editions (full detection). The preview fails if the library load fails. The run reads the Owned list and wishlist once from the server, checks Hardcover before adding a library entry, and pauses the offline queue. Deletion re-reads the lists and deletes only lists whose books were all in the preview.
- Store location: `ModelConfiguration(groupContainer: .none)`, so the store stays in Application Support where builds before the App Group entitlement wrote it (with `.automatic` it moved to the group container and orphaned queued writes). A store that cannot open falls back to an in-memory store instead of `fatalError`. Note: development builds from Stage 4 to 5b wrote to the group container; anything queued only there on a test device is not carried over.
- Reading lifecycle and display: audiobook detection uses edition, physical and reading format (`BookFormat.detect`). Changing the reading edition also moves the open read's `edition_id` and carries the new edition's audio length. Finishing with no open read no longer invents a start date. A new read starts with its own (empty) progress. The percent tab starts from current pages or time. Audiobook progress bars use listened time. Dates are Gregorian whatever the device calendar. The page-progress intent refuses audiobooks. `lastReadAt` is cached and set by local progress, so the Currently Reading order survives a cache-only load. Read-history edits that finish the open read (or reopen the latest read) offer the matching status.
- Quick owned and wishlist actions (Library swipes, menus, series counts) use any owned or wished edition, not only the reading edition. With one copy they remove it; with several they send the user to the book screen to choose.
- Spotlight no longer traps on a duplicate book id.
- Read-after-write lag: `docs/LIVE_RESULTS.md` (live calls, 2026-10-10) records that an Owned-list read straight after `edition_owned` did not show the new row yet. For 60 s after a write syncs (`LibraryManager.settleWindow`), a reload keeps the local result for that book or list row (status, rating, edition, progress, open read, adds and removals), and goals keep a just-created or just-deleted goal. The same notes record `edition_owned` as idempotent on the live account; the queue still checks the Owned list first, which stays correct either way.

Stage 5c deferred (not done, and why):
- Custom wizard mappings (old `ListMapping` rows pointing at non-`[DJ]` lists) are not migrated. Reading them needs the removed model back in a versioned schema. Check whether any account used custom mappings before building it.
- Starting a book again after DNF, Want to Read or Ignored reuses a read that was left open. Asking "continue or start fresh" needs a product decision and a prompt in the status flow.
- Switching the reading edition mid-read moves the read's edition but does not rescale recorded pages to the new page count; rescaling silently would change what the user entered.
- The `[DJ]` migration still writes directly (it has its own preview, progress and failure list, and the queue is paused while it runs). ISBN import submission (`upsertBookByISBN`) is direct because the scan flow needs its answer and already tracks pending imports.

### Stage 5d: Second senior review and live test target
- [x] Review of sync, ownership and every Hardcover write path; findings fixed with regression tests
- [x] Edits and notes in the offline queue (confirmed: status, rating, edition, progress, reads, read history, review, journal, notes, visibility, owned editions, wishlist and goals all go through `SyncManager`; only the `[DJ]` migration and ISBN import submission write directly)
- [x] Opt-in live API test target `DustjacketLiveTests` (scheme `DustjacketLive`), documented in `docs/LIVE_TESTING.md`
- [x] Full build + test pass (iPhone 17 simulator, 185 tests, 0 failures); the live target builds (`build-for-testing`) and was not run

Stage 5d notes (2026-10-10):
- Queued add for a known entry: `insert_user_book` returned early when the library already knew the user_book id (a reload found it, or a replay after an interrupted insert), so the status the user chose was never sent. It now sends that status with `update_user_book`.
- Re-adding an edition while its removal is running: the finished removal deleted every local row for the edition, including the re-add queued behind it, so the copy vanished until a reload caught up. The removal now keeps a row whose add is still queued.
- Offline relaunch: edition-list changes were cached only after a successful server load, and the cache load ignored the queue. An owned or wished edition added offline disappeared after an offline relaunch, a removed one came back, and a removed book came back from the cache. Edition-list changes are now cached as they happen, the cache load hides rows and books with a queued removal and drops unsynced adds that are no longer queued, and removing a book deletes its cached row.
- Journal entries: queued entries lived only in the detail screen's memory and were never cleared, so an entry vanished when the screen was reopened offline and showed twice after it synced and the screen reloaded. They are now rebuilt from the queue on every load.
- `[DJ]` migration: rows it adds directly (owned editions, wishlist rows, Want to Read entries) are now applied locally and kept through the settle window, so the library does not show them missing while Hardcover's reads lag behind the writes.
- Project: explicit `Dustjacket` and `DustjacketLive` schemes in `project.yml`. Without them, Xcode's autocreated app scheme would add every hosted test bundle, including the live one, to its test action.
- Live tests: read-only tests run with a token; write tests also need `DJ_LIVE_ALLOW_WRITES=1` and `DJ_LIVE_ACCOUNT` matching the token's username, and fail without writing if the account differs. They pick a well-known book that is not in the test library and clean up in teardown blocks. They record whether `edition_owned` toggles, whether `review_raw` is filled from `review_slate`, and whether a progress-only `update_user_book_read` keeps `started_at` and `edition_id`.

Stage 5d deferred (not done, and why):
- Whether a partial `update_user_book_read` keeps the fields it was not sent is unverified. The app sends only changed fields on every progress update. If the live test shows `started_at` or `edition_id` cleared, the queue must send the open read's known values with each update.
- Books that exist only through an owned or wished edition (no user_book) are not in the offline cache, so after an offline relaunch they are missing from Library until a load succeeds. Caching them needs book fields on `CachedListEdition` (a store change).
- `docs/LIVE_RESULTS.md` (manual live calls on the main account) is referenced by the Stage 5c notes but is not committed; it is the user's file.

### Stage 5e: Final sync check
- [x] Final-check findings re-verified and fixed with regression tests (`DustjacketTests/FinalCheckTests.swift`)
- [x] Full build + test pass (iPhone 17 simulator, 195 tests, 0 failures, two consecutive runs). One earlier run had the test runner killed (SIGTERM, no assertion failure) during `testADeletedReadStaysGoneAfterItsDeleteSyncs`; it did not recur in 6 isolated iterations or 2 full runs. Watch for it.

Stage 5e notes (2026-10-10):
- Re-adding a removed book: a reload hid the book for 60 s after its delete synced (it was keyed by book id), and an offline relaunch hid a book whose removal and re-add were both queued. Reloads and the cache now hide a book only while its latest queued library write is a delete (`MutationQueue.bookIdsPendingRemoval`), and drop a server row only when its user_book id was deleted moments ago, so a re-added copy (new id) stays.
- Read lag in the queue's server checks: `insert_user_book` no longer adopts a user_book this session just deleted, the open-read insert no longer reuses a read just deleted, `mark_edition_owned` and `insert_wish_edition` no longer adopt a list row just removed, a reload drops a just-removed row instead of letting it replace the re-added one, and id lookups skip deleted ids. A write whose executor checks Hardcover first (adopting inserts, opening a read, deleting a read) that fails in a way that may have applied waits at least 15 s (`readLagRetryDelay`) before it is replayed, and user actions do not skip that wait.
- Detail screen: notes, visibility, review and read-history edits are now applied to the screen's base copy as well as the queued overlay, and writes that synced are recorded (`LibraryManager.noteDetailWriteSynced`) and applied again to any copy read within the settle window. A synced edit no longer reverts when another change rebuilds the overlays, editors are seeded with the saved value, and a lagging reload does not bring back the old text or dates.
- Offline detail cache: updated whenever the user saves notes, visibility, a review or a read edit, and after a load only once synced writes are applied, so the offline copy is the user's last saved text. Reads are cached too (`CachedBook.readsData`), so read history can be seen, edited and deleted offline; the edits sync later.
- Unreachable while connected: a write that never reached Hardcover (DNS failure, captive portal) while the device still reports a connection is retried after 30 s (`unreachableRetryDelay`) without counting an attempt. Before, nothing retried it until another trigger.
- `[DJ]` migration: a session generation stops a running migration (and a preview) after sign-out, before its next write, without resuming the queue or touching the next session's library.

### Stage 6: Rate limits, live drift and Sign in with Hardcover (2026-10-10)
- [x] Rate limiting: token bucket by top-level field cost (10 burst, 1/s), 429 retry for reads, fewer requests at launch and refresh (details in docs/LIVE_RESULTS.md)
- [x] Live schema drift fixed: goals order, `user_books.reading_format_id`, `delete_goal` (docs/LIVE_RESULTS.md)
- [x] Sign in with Hardcover (OAuth) per docs/OAUTH.md; personal tokens remain as the secondary option
- [x] Full build + test pass (iPhone 17 simulator, 243 tests, 0 failures); live read-only suite 16/16
- Note: the ground rule "never call the live API" was relaxed for this stage at the user's request (introspection and the read-only live suite only).

### Stage 7: Hardcover-managed reads and a live harness that fails fast (2026-10-11)
- [x] Read lifecycle follows Hardcover's server-side reads: status changes only, no read inserts on start, re-read or resume, no `finished_at` on finish
- [x] `insert_user_book` can carry `privacy_setting_id`; live temporary entries are Private from creation
- [x] Live harness hang found and fixed; live lifecycle test rewritten for the new contract, plus a status-change table test
- [x] Full build + test pass (iPhone 17 simulator, 252 tests, 0 failures); live read-only suite 16/16; live write tests built, not run by the agent

Stage 7 notes:
- Contract (docs/LIVE_RESULTS.md, "Hardcover manages reads itself"): 1 → 2 opens a read, 2 → 3 finishes it with the full page count, 3 → 2 opens a new one, 2 → 4 / 4 → 2 / 2 → 5 / 5 → 1 leave it alone, and inserting with status 2 opens one. `ReadLifecyclePlanner` now plans `.setStatus` and `.updateOpenRead(progress)` only. `ReadLifecyclePlanner.serverReadEffect` mirrors the table locally: Start shows an open read with no progress, Finish closes it with progress = page count, Paused and Did Not Finish keep it (read history shows an open read on a DNF book as "not finished"). Every status change (status menu, Library swipes and menus, read-history suggestions, Home, intents) goes through `ReadingProgressManager`.
- Adoption: after `insert_user_book` or `update_user_book` with status 2 syncs, the queue adopts Hardcover's open read: the id it already knows (resume), the `open_reads` in the mutation's reply, or a look-up repeated over `MutationQueue.openReadLookupDelays` (1 + 2 + 3 + 4 + 5 s, for the read lag). A failed look-up does not fail the status write. Status 3 records the finished read as closed (`LibraryManager.isUsableOpenRead`), so a quick re-read never adopts a read that still lags as open. Deleted reads are skipped the same way.
- Progress (`update_user_book_read`) resolves the open read when it runs: local id, then the same repeated look-up. Only if the book is status 2 on Hardcover and still has no open read after the whole look-up (for example its read was deleted in read history) does the executor insert one, and it then adopts that id. A timeout on that insert is retried after the read-lag hold (`checksServerBeforeWriting` now includes progress), and the replay finds the read instead of adding another. Progress waits behind a failed Currently Reading status write. Status 4 or 1 on the server fails the row rather than inventing a read.
- Removed: `SyncManager.enqueueInsertUserBookRead`, the planner's `insertRead` step and finish date, `applyReadInserted`. `insert_user_book_read` is used only for past reads from read history. Rows queued by older builds still run: a legacy open-read insert becomes a progress write, and a legacy finish (insert or update with `finished_at`) is skipped once Hardcover has finished the read.
- Queue state: queued status changes to 2 or 3 count as read writes (`pendingReadWrites`, `queuedOpenReadState`, the reload overlay), so offline relaunches and reloads keep the expected open read and progress.
- Live harness hang (root cause): `LiveTestCase.setUp` set `continueAfterFailure = false`. In an async test with an async `@MainActor` teardown block (every write test's cleanup), a failed assertion makes XCTest try to interrupt the test; the session log ends with "Preparing to exit process to interrupt test (... isInvocationAsync=1, overridesAsyncSetUpOrTearDown=1)" and "entering indefinite wait loop" for the teardown block, which can never get the main actor. Reproduced in a throwaway unit test (hung past 90 s; without the teardown block it ended in 0.2 s). The failing assertion was the old test's "two open reads" check. Fix: `continueAfterFailure` stays true, stop-worthy checks throw (`try XCTUnwrap`, `require`), each `eventually` probe is limited to 45 s, the app-path drain to 120 s, and `executionTimeAllowance` is 240 s when test timeouts are on (`-test-timeouts-enabled YES`).

### Stage 8: Sign in again, OAuth-only sign-in, rating semantics, review round trip (2026-10-11)
- [x] An expired or rejected session pauses the queue and keeps every change; "Sign in with Hardcover" again resumes it, for the same account only (docs/OAUTH.md, "Sign in again")
- [x] OAuth-only sign-in in every build configuration: the personal-access-token entry, token help and Replace Token UI are removed (user request, 2026-10-11). A PAT already in the Keychain keeps working until it fails, then the sign-in-again prompt appears. No token or key in the app
- [x] Rating semantics: rating Want to Read or Currently Reading marks the book Read (and finishes the open read); confirmation before rating; the queued write carries status 3; local state mirrors it
- [x] Review round trip: blank-line-separated blocks are slate paragraphs; read back prefers the slate, falls back to `review_raw`; re-saving never grows
- [x] Live write tests updated (rating on status 1 → 3, rating on Currently Reading finishes the read, app-path rating, review compared with the app's read-back); not run by the agent
- [x] Full build + test pass (iPhone 17 simulator, 282 tests, 0 failures); Release build for the simulator succeeds; `DustjacketLive` builds for testing

Stage 8 notes:
- Intents: none set ratings. Write intents queue as before while paused and say the change syncs after signing in again.
- An install that never recorded its account id is asked to confirm the account before a sign-in-again is stored (the only case where the id cannot be compared).
- `TokenInput.normalized` stays for the Keychain migration and the live harness; `tokenPageURL` and the paste UI are gone.

### UX feedback & motion (2026-10-11)
From the first on-device session: "Preview migration" gave no sign it was working, and popups cut in hard.
- [x] Shared kit in `Views/Components/Feedback.swift`: `AsyncButton` (inline spinner plus working text, disabled while running, so no double taps), `WorkingRow` and `CountedProgressView` ("12 of 37" with a rolling count), redacted skeletons, `ToastCenter` + `.toastHost()` (glass capsule confirmations that say "Will sync when you're online" when offline), `Motion` helpers (`motionAnimation`, `revealTransition`) that fall back to a cross-fade with Reduce Motion, and `BookZoomRoute` for the cover-to-detail zoom.
- [x] Migration: the preview shows each step at once ("Checking your [DJ] lists…", "Loading your library…", counted edition lookups with the current title, "Building the preview…"), scrolls to the preview, runs with a counted bar and the current book, and ends in a summary (or a visible failure) with success, warning or error haptics. Deletion is counted too. `DJListMigrationManager` publishes `statusText`, `currentItem`, `stepCompleted`/`stepTotal`, `isDetecting` and `isDeleting`; failure rows name the book.
- [x] Every write gives feedback: status, rating, copies, reading edition, progress, review, journal, notes and read edits play a haptic and a brief toast; errors stay alerts or inline messages. Pending rows keep their "Syncing" mark and the toolbar sync icon turns while changes are sent.
- [x] First loads show skeletons or a status line (Home, Library, lists, activity, goals, editions, Discover, stats); every load error has an inline Try Again with a spinner.
- [x] Motion: banners, scanner overlays, sections that arrive with the server load, filter/scope/sort/layout changes, empty-to-loaded swaps and the sign-in swap all animate; counters use `.numericText`; status and toolbar icons use symbol effects; Home and Library covers zoom into the book.
- [x] Dialog anchoring (on-device report): on iOS 26+ a confirmation dialog anchors as a popover to the view it is attached to. Sign Out was attached to the whole list and pointed at the wrong row. Sign Out is now an alert on its button; remove-from-library is on the Status menu; the rating dialog is on the stars; migration apply/delete are on their buttons; copy removal and read deletion (started from swipe actions) and the read status suggestion are alerts.
- [x] Tab bar: the physical device runs iOS 27.0.1. In the iOS 27 SDK, `UITabBarController.prominentTabIdentifier` says a search tab gets the separate prominent treatment by default only when it activates search automatically. The app now sets `.tabViewSearchActivation(.searchTabSelection)` and declares Search last (Home · Library · You, then Search). On the iOS 26.5 simulator Search was already split off with or without this; iOS 27 behaviour is not verified (no iOS 27 simulator runtime installed).
- [x] Fixes found on the way: the New Goal sheet had no navigation stack (no title, Cancel or Create); Home's goal bars divided an already 0–1 fraction by 100.
- [x] `#Preview`s: migration (checking, preparing, ready, running, finished, failed), session-expired banner, async buttons, progress rows, toasts.
- [x] Full build + test pass (iPhone 17 simulator, 283 XCTest + 11 Swift Testing, 0 failures).

### Copies, editions and Home shelves (2026-10-11)
From the device: copy rows did nothing when tapped, there was no way to turn a wanted edition into an owned one, the migration's edition guesses (for example a Swedish "Mortal Engines" hardback labelled English) could not be corrected, and Home's Recently Added and Want to Read showed the same books.
- [x] Copy rows are interactive. Tapping opens a sheet (`CopyActionsSheet`, medium and large detents): wanted copies lead with **I Own This Now**, owned copies offer **Move to Wishlist**; both have **Change Edition…**, **Set as Reading Edition** (when it is not already), **View on Hardcover** and **Remove** (confirmation anchored to the button). Leading swipe flips own/want, trailing swipe removes (alert), and a context menu has the same actions with a large cover preview. Toasts, haptics and motion as elsewhere.
- [x] Moves and edition changes are one logical action of two queued writes (`CopyActions`): the add to the new list (`mark_edition_owned` or `insert_wish_edition`, both check Hardcover first, so a replay adopts the row instead of adding a second), then `delete_list_book` on the old row (a row already gone counts as removed). The removal carries `afterListKind`/`afterEditionId` and waits (stays pending) while that add has failed, so the user never loses the old row without the new one. Offline, both stay queued and the optimistic state is cached; a second tap does nothing. Changing an unsynced copy cancels its queued add instead. No new mutations.
- [x] Change Edition opens the picker on the copy's format (switchable). If the replaced copy was the reading edition, an alert offers "Change Both" or "Copy Only" (asked after the picker closes).
- [x] Edition picker (`EditionPickerSheet`, used by Change Edition, Add a Copy You Own, Want a Specific Edition and the reading edition): cover, format, **publisher (prominent)**, release date, language, pages or audio length, ISBN-13, readers, and Owned / Wanted / Reading / This Copy tags. Segmented format filter, search by publisher, title or ISBN (hyphens ignored), and `EditionRanking` order: format match, the device language (`Locale.current` → `editions.language { code2 code3 language }`), then `users_count`, then id. `language` was checked in the schema and with a live read-only query (2026-10-11): e.g. `{ code2: "en", code3: "eng", language: "English" }`, and `null` for some editions. The edition selection now includes `language`.
- [x] Migration guesses (`DJListMigrationPlanner.bestEdition`): the user's language, then the publisher of the book's reading edition, then `users_count`, then id. The plan records `guessedOwned`/`guessedWished` (the user's own reading edition is not a guess) and the run stores each created copy in `GuessedCopyStore` (UserDefaults, keyed by account id, with the list-row id). Copies from a run before this change are found once per account by `GuessedCopyBackfill`: a native row of the same kind and format as a `[DJ]` list the book is still in, whose edition is not the reading edition (needs the old lists to still exist).
- [x] Guessed copies show **Check edition** with one-tap **Looks Right** and **Change…** (rows, sheet, menu). Settings → Migration shows "N copies were matched automatically" with **Review Matched Copies** (`GuessedCopiesView`); the finished migration summary links there too. A guess follows its edition across own/want moves; changing or removing the copy clears it; the review list drops guesses whose copy is gone after a full load.
- [x] Home (`HomeShelves`): Reading Now, Paused, **Recently Added** (owned copies by `list_books.date_added` and new library entries by `user_books.created_at`, with the owned copy's format badge; wanted-only books are left to the Wishlist), **Wishlist** (wanted editions with format badge), **Want to Read** (status 1). A book appears on one shelf only; empty shelves are hidden; each header has **See All**, which switches to the Library tab with the matching segment, status and sort (`AppRouter.libraryRoute`). `date_added` and `created_at` were checked live (`2026-10-11T12:49:54.604338+00:00` and `date_added: "2026-10-11"` on user_books). `Book.addedAt` and `EditionListEntry.dateAdded` are cached; local adds are stamped now. Note: migrated copies share one timestamp, so right after a migration Recently Added is mostly those copies.
- [x] Book detail Edition section: the reading edition is a row with its cover, format and "publisher · year", and a **Change** button (or "Not chosen" with **Choose**), plus pages or length, language and ISBN-13.
- [x] `#Preview`s: copy rows, copy sheet (wanted, owned), edition picker, Home shelves.
- [x] Tests: `CopyActionsTests` (own/want order and offline sync, reverse move, removal waits behind a failed add then runs after retry, replay adopts an existing row, already-owned edition, change edition order and reading-edition flag, unsynced change cancels the add, offline change survives a relaunch from the cache) and `CollectionLogicTests` (shelf de-duplication and badges, timestamp parsing, picker ranking and search, locale language, migration guess ranking and guessed sets, guessed store per account and backfill flag, backfill candidates).
- Live checks needed: the edition page URL `https://hardcover.app/books/<slug>/editions/<id>` used by View on Hardcover (not verified; falls back to the book page when the slug is unknown). A device pass of the copy sheet, swipes, context menu preview, the guessed badge buttons inside list rows, and See All switching tabs. No new mutations are used; moves reuse `edition_owned`, `insert_list_book` (wishlist) and `delete_list_book`, already covered by the live write tests.

## Needs the user (cannot be verified by agents)
- Physical-device scanner check: barcode and text (ISBN) recognition, batch mode haptics and the sound (system sound 1057), camera restart, and scanner overlay `.glassEffect` look.
- Run `DustjacketLiveTests` (see `docs/LIVE_TESTING.md`) with a throwaway account and record the observations. It covers most of the items below. Live API smoke test with a real token, run by the user only: `edition_owned` toggle behaviour and retry after an ambiguous failure; `books.rating` and `books.ratings_count` in the detail header; `user_book_reads(where: finished_at is null)` for the open read; `getFinishedReads(since:)` for stats; `books_trending` ids query; series `book_series` missing volumes; review text after a slate save (`review_slate` versus `review_raw`).
- Signed build with the developer team: App Group `group.com.campanale.dustjacket` container is non-nil, widgets show the current book (Home Screen small and medium, Lock Screen circular and rectangular), widget deep links `dustjacket://book/<id>`, and the Lock Screen accent colour.
- Intent sheets opened from `AppRouter` (`BookDetailView` and `ScannerView` from Shortcuts and widgets) on device.
- Siri and Shortcuts phrases (`DustjacketShortcuts`) and the Spotlight result for a library book, including a tap that opens the book.
- Sign-in on device: Sign in with Hardcover (approve, land signed in, "Dustjacket" listed under Authorized Apps, gone after sign-out). Sign in again after an expired session (revoke Dustjacket on hardcover.app to force it): the banner shows the queued count, the same account resumes and syncs, a different account is refused.
- Rating confirmation on device for Want to Read and Currently Reading books, and the live write run of the new rating tests.
- On iOS 27: Search appears as the separate trailing button, and tapping it focuses the field. If it is still inline, report it; the fallback is a plain Search tab ordered before You.
- Motion and feedback pass on device: migration preview/run progress, toasts, cover zoom, and Reduce Motion (cross-fades only).
- Accessibility, VoiceOver and Dynamic Type passes across Home, Library, Search, You, book detail and the sheets (Stage 3 checklist item).
- Run the `[DJ]` migration on the real account, check the result on Hardcover, then decide whether to delete the old `[DJ]` lists.
- App Group and widget signing in the developer account.
- Live API smoke test for the Stage 5c write changes: `delete_list { success }`, `delete_goals_by_pk`, a delete of a row that is already gone (null result), clearing a rating with `rating: null`, `update_user_book` with `private_notes`/`privacy_setting_id`, `update_user_book_read` with explicit nulls, the `invalid-jwt` error code for an expired or revoked token, and the filtered Owned-list and wishlist row lookups.
- Read history, notes and visibility now go through the queue (decided 2026-10-10 at the user's request).
