<p align="center">
  <img src=".github/assets/logo.png" alt="Dustjacket app icon" width="120" />
</p>

<h1 align="center">Dustjacket</h1>

<p align="center">
  A native iPhone companion for your <a href="https://hardcover.app">Hardcover</a> book collection.
</p>

<p align="center">
  Track which editions and formats you own, what you still want, and how far through each book you are, and keep it all in sync with Hardcover.
</p>

<p align="center">
  <img src=".github/assets/hero.jpg" alt="Dustjacket home screen" width="320" />
</p>

<p align="center">
  <strong>SwiftUI</strong> · <strong>SwiftData</strong> · <strong>WidgetKit</strong> · <strong>App Intents</strong> · <strong>VisionKit</strong> · <strong>Hardcover GraphQL API</strong>
</p>

<p align="center">
  <a href="https://dustjacketapp.com">Website</a>
</p>

## What it does

- **Your collection, by edition.** Owned copies are stored as Hardcover owned editions, so a book can have a hardback and an ebook owned at once. Each copy shows its format, publisher, year and page count where Hardcover has them.
- **A wishlist of specific editions.** Want a book, or a particular edition of it. Wanted editions live in a private Hardcover list named "Dustjacket Wishlist".
- **Reading progress that follows the book.** Starting a book makes Hardcover open a read, and the app records progress on that read and never adds another. Finishing marks the book Read, and Hardcover sets the finish date. Re-reading after finishing starts a new read. Percentages convert to pages, or to listening time for audiobooks.
- **Scanning.** Scan a barcode or a printed ISBN to find a book's edition, then mark it owned or wanted. Batch mode adds several copies in one pass, with undo for each.
- **Browsing.** Home (currently reading, paused, recently added, want to read, goals), a Library with Owned, Wishlist and All segments, status, format and series filters, search and sorting, series views with owned, read and missing volumes, and a You tab with stats, goals, your lists and activity.
- **Offline writes.** Changes are saved on the device first and sent to Hardcover when you are back online. Failed changes stay visible in Sync with Retry and Discard.
- **Widgets, Shortcuts and Spotlight.** A Currently Reading widget (Home Screen, small and medium) and a Reading Progress widget (Lock Screen). Shortcuts and Siri can update progress, mark a book finished, open a book or start a scan. Library books are searchable in Spotlight.

## Your data and the one-time list migration

Earlier versions of Dustjacket stored your collection in eight `[DJ] Owned` and `[DJ] Want` lists. The current version uses Hardcover's own Owned list and the private wishlist instead.

If Dustjacket finds old `[DJ]` lists on your account, it offers a one-time migration in **You > Migrate [DJ] Lists**. The migration:

1. Shows a preview of every change before anything is written.
2. Runs only after you confirm.
3. Reports each step that could not be applied.

Deleting the old lists is a separate step. It appears only after a migration has finished with no failures, and it asks you to confirm again.

## Requirements

- iOS 26.0 or later
- Xcode 26 or later
- A [Hardcover](https://hardcover.app) account

## Getting started

1. Clone the repository.

   ```bash
   git clone https://github.com/pcamp96/dustjacket.git
   cd dustjacket
   ```

2. Generate the Xcode project (it is generated from `project.yml`) and open it.

   ```bash
   xcodegen generate
   open Dustjacket.xcodeproj
   ```

3. Set your signing team for the `Dustjacket` and `DustjacketWidgets` targets under **Signing & Capabilities**. The App Group `group.com.campanale.dustjacket` is needed for widgets to show data.
4. Build and run on a device or a simulator.
5. Tap **Sign in with Hardcover** and approve Dustjacket on Hardcover (OAuth with PKCE; see [docs/OAUTH.md](docs/OAUTH.md)). Sign in with Hardcover is the only sign-in option. No token or key is built into the app, and you never paste one.

Your sign-in is stored in the Keychain. A personal access token saved by an older version keeps working until Hardcover rejects it; then the app asks you to sign in with Hardcover again. Signing out revokes the sign-in and removes the cached library, pending writes, pending scan imports, widget data and Spotlight entries.

## Development

`project.yml` is the source of truth for project settings. Regenerate the project after changing it.

```bash
xcodegen generate
xcodebuild -project Dustjacket.xcodeproj -scheme Dustjacket -destination 'platform=iOS Simulator,name=iPhone 17' build
xcodebuild -project Dustjacket.xcodeproj -scheme Dustjacket -destination 'platform=iOS Simulator,name=iPhone 17' test
```

The unit tests use a mock Hardcover service and an in-memory SwiftData store, so they never call the live API. Camera, barcode scanning, widget data (App Group) and Siri or Shortcuts phrases need a signed build on a physical device.

An opt-in `DustjacketLiveTests` target (scheme `DustjacketLive`) checks the real service against the live API with a token from a separate test account. It is not part of the `Dustjacket` scheme, and every test skips without a token. See [docs/LIVE_TESTING.md](docs/LIVE_TESTING.md).

## Architecture

| Layer | Description |
| --- | --- |
| `Services` | `GraphQLClient` (`URLSession` + `Codable`, rate-limited to 55 requests a minute), `HardcoverService` and its extensions by area, Keychain, ISBN lookup, the review slate helpers, and the widget and Spotlight publishers |
| `Managers` | Shared state. `LibraryManager` holds the library and per-edition ownership. `MutationQueue` and `SyncManager` run offline writes. `ReadLifecyclePlanner` and `ReadingProgressManager` run the reading lifecycle. `DJListMigrationManager` runs the one-time migration |
| `Models` | Domain types such as `Book`, `EditionListEntry`, `ReadingStats` and the library query engine |
| `Persistence` | SwiftData models for the offline cache, cached list editions, queued writes and pending scan imports |
| `Views` | SwiftUI screens and reusable components |
| `Shared` | Code compiled into both the app and the widget extension: the widget snapshot and deep links |
| `DustjacketWidgets` | WidgetKit extension |

### Key design decisions

- **Ownership is per edition.** The Owned list and the wishlist are read from Hardcover and cached on the device, so the app shows what Hardcover holds.
- **Every write is queued and ordered.** Status, rating, progress, reads (including read-history edits, deletes and past reads), reviews, journal entries, private notes and visibility, owned editions, the wishlist and goals all go through one offline queue. Writes that depend on an id resolve it when they run (locally, then on Hardcover). Consecutive progress updates merge, and repeated note, visibility, review or read edits keep only the latest values. Removing something that has not synced cancels the pending add. The one-time `[DJ]` migration writes directly, with its own progress and failure list, and pauses the queue while it runs.
- **No blind retries.** Nothing is sent while offline, and an offline attempt is not counted. Rate limits and server errors on writes that are safe to repeat are retried with backoff. A timeout or server error on a write that is not safe to repeat is marked "outcome unknown" for you to check, so a write is never applied twice. The queue checks Hardcover's state before toggling an owned edition, adding a library entry, or opening or finishing a read. Writes that depend on a failed add wait for it instead of failing too.
- **Server state, with local edits kept.** A library reload keeps queued status, rating, edition, progress and read edits, and keeps a book you removed hidden until the removal syncs.
- **An expired session pauses syncing, it does not sign you out.** When Hardcover ends the session (`invalid_grant`, or a token it keeps rejecting), the queue pauses, every queued change and the cached library are kept, and a banner says "Your Hardcover session expired. Sign in again to sync N changes." Signing in again is accepted only for the same Hardcover account (checked with `me { id }`); a different account is refused, with "Sign Out and Discard N Changes" as the explicit alternative. Shortcuts still queue changes while paused and say they will sync after you sign in again.
- **A rating can change the status, as on Hardcover.** Rating a Want to Read or Currently Reading book makes it Read (and finishes the current read); the app asks first, sends that status with the rating, and shows it at once. Paused and Did Not Finish are unchanged, and clearing a rating never changes the status back.
- **Reviews are saved as `review_slate`.** Each blank-line-separated block is a paragraph, which matches how Hardcover builds `review_raw`, so saving an unchanged review never adds blank lines. A saved slate is read first, with `review_raw` as the fallback.
- **No third-party packages.** Images use `AsyncImage` with a larger `URLCache`.

## Known limits

- Hardcover's `edition_owned` mutation can act as a toggle. The app checks the server before calling it, but a live token has not been used to confirm every edge case.
- Notes, visibility and the review replace the whole field, so editing them needs a copy loaded from Hardcover on this device (the last loaded copy is cached for offline editing).
- Scanning an ISBN that Hardcover does not know submits an import straight away (it needs a connection), and the scan is then checked again later.
- Live Activities are not included.

## Project structure

```text
Dustjacket/
├── App/              Entry point, root navigation and sign-in gate
├── Intents/          App Intents, App Shortcuts and entities
├── Managers/         Shared app state, sync and migration
├── Models/           Domain models and view logic
├── Persistence/      SwiftData cache and queue models
├── Services/         Hardcover API, Keychain, ISBN lookup, widgets and Spotlight
├── Theme/            Shared styling
└── Views/            SwiftUI screens and components
DustjacketWidgets/    WidgetKit extension
Shared/               Code shared by the app and the widget extension
DustjacketTests/      Unit tests
DustjacketLiveTests/  Opt-in tests against the live Hardcover API
docs/                 Modernization notes and the Hardcover schema reference
```

## License

This project is licensed under the MIT License. See [LICENSE](LICENSE).
