# Live Hardcover API tests

`DustjacketLiveTests` checks the app's real `HardcoverService` and `GraphQLClient` against the live Hardcover API. It is opt-in:

- It runs only from the **`DustjacketLive`** scheme. The normal `Dustjacket` scheme's test action does not include it, and the normal suite never depends on it.
- Every test skips unless a token is supplied through the environment. Nothing reads the Keychain.
- The token is never printed, logged or attached to the results.

## 1. Use a separate throwaway account

**Never use your main Hardcover account for these tests.** The write tests add and remove library entries, reads, reviews, notes, owned editions and a wishlist list. They clean up after themselves, but a crash or a lost connection mid-test can leave something behind.

1. Create a second Hardcover account that you use only for testing.
2. Signed in as that account, create a personal API token at <https://hardcover.app/account/api>.
3. Note the account's username. The write tests check it before writing anything.

## 2. Store the token in a file

Keep the token out of your shell history and out of the repository:

```bash
mkdir -p ~/.config/dustjacket
chmod 700 ~/.config/dustjacket
pbpaste > ~/.config/dustjacket/live-token   # or paste it with an editor
chmod 600 ~/.config/dustjacket/live-token
```

A leading `Bearer ` and surrounding whitespace are removed when the file is read.

## 3. Run

xcodebuild passes any `TEST_RUNNER_<NAME>` variable to the test process as `<NAME>`. Use an absolute path for the token file: inside the simulator, `~` is the simulator's home, not yours, so let your shell expand `$HOME` first.

**Read-only tests** (safe on any account, but still use the test account):

```bash
TEST_RUNNER_DJ_LIVE_TOKEN_FILE="$HOME/.config/dustjacket/live-token" \
xcodebuild -project Dustjacket.xcodeproj -scheme DustjacketLive \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  test -only-testing:DustjacketLiveTests/LiveReadTests
```

**Read and write tests** (test account only):

```bash
TEST_RUNNER_DJ_LIVE_TOKEN_FILE="$HOME/.config/dustjacket/live-token" \
TEST_RUNNER_DJ_LIVE_ALLOW_WRITES=1 \
TEST_RUNNER_DJ_LIVE_ACCOUNT="your-test-username" \
xcodebuild -project Dustjacket.xcodeproj -scheme DustjacketLive \
  -destination 'platform=iOS Simulator,name=iPhone 17' test
```

| Variable (without `TEST_RUNNER_`) | Meaning |
| --- | --- |
| `DJ_LIVE_TOKEN_FILE` | Absolute path to a file that holds the token. Preferred. |
| `DJ_LIVE_TOKEN` | The token itself. Avoid it: it ends up in shell history and process listings. |
| `DJ_LIVE_ALLOW_WRITES` | `1` enables the write tests. Without it they skip. |
| `DJ_LIVE_ACCOUNT` | The test account's username. Write tests skip without it, and **fail without writing anything** if the token belongs to a different account. |

The results bundle path is printed at the end of the run. Open it in Xcode (or run `xcrun xcresulttool`) to read the recorded observations. Each one is an activity and an attachment named after what it checks, for example "edition_owned called twice".

### Letting an agent run them

An agent may run these only when you ask it to in the conversation. It needs no token in its context: give it the command above, with the token in the file. Agents must never read the token file, print it, or run the write tests without `DJ_LIVE_ACCOUNT` set to the throwaway account.

## What each test proves

### Read-only (`LiveReadTests`)

| Test | Proves |
| --- | --- |
| `testValidateTokenReturnsTheAccount` | `me` accepts the token and decodes into `HardcoverUser` (the sign-in check). |
| `testOwnedListDiscoveryAndRowsDecode` | The native Owned list is found by slug `owned` (exactly one), and its rows decode with `edition_id`. Records the list id, size and any rows without an edition. |
| `testLibraryPagingDecodes` | `me.user_books` pages by `limit`/`offset` with no overlap, the full paged load works, and the `open_reads` alias is accepted. Records how many editions have an empty `edition_format`. |
| `testLibrarySnapshotMatchesSeparateLoads` | The combined first-page load (library, Owned list and wishlist under one `me`, one rate-limit token) returns the same rows as the three paged loads. |
| `testUserBookDetailDecodes` | The detail screen's `user_books` query (reads, journal, notes, review) and `getBookDetails` decode. |
| `testUserListsDecode` | `me.lists` with list books (the `[DJ]` detection read) decodes. |
| `testOwnedAndWishlistRowLookupsDecode` | The filtered Owned-list and wishlist row lookups the queue runs before writing are accepted. |
| `testEditionByISBNDecodes` | The scanner's ISBN lookup decodes. |
| `testFinishedReadsForStatsDecode` | The Stats query `getFinishedReads(since:)` is accepted and decodes. |
| `testGoalsDecode` | `me.goals` decodes. |
| `testSearchFindsAWellKnownBook` | `search` returns hits with numeric book ids. |
| `testEditionsByBookDecodeIncludingAudioAndFormat` | Editions by book decode, including `audio_seconds`, `edition_format`, `physical_format` and `reading_format`, ordered by `users_count`. Records the format mix the app detects. |
| `testBookSynopsisAndCommunityRatingDecode` | The detail header's `description`, `rating` and `ratings_count` decode. |
| `testSeriesVolumesDecode` | `book_series` by `series_id` (missing volumes in the Library series view) decodes. |
| `testFeaturedAndPopularListsDecode` | Featured and popular public lists, and a list detail page, decode. |
| `testTrendingBooksDecode` | `books_trending` ids, then the books by id. |

### Writes (`LiveWriteTests`, test account only)

Each test picks a well-known book (by searching "Project Hail Mary", "The Hobbit", "Dune", and so on) that is **not** in the test library, works on it, and removes everything it added in teardown blocks that run even when the test fails.

| Test | Proves |
| --- | --- |
| `testUserBookStatusRatingAndReviewRoundTrip` | `insert_user_book`; `update_user_book` through statuses 2, 3, 4, 5, 6 and back to 1; a rating of 3.5, then cleared with an explicit `null`; a `review_slate` save fills `review_raw`, and the app reads the same text back. |
| `testReadLifecycleKeepsOneOpenRead` | `insert_user_book_read` with `started_at` and `edition_id`; two progress-only `update_user_book_read` calls leave **one** open read at the latest page; the library's `open_reads` alias finds it; finishing sets `finished_at`; `delete_user_book_read` removes it, and a second delete is treated as done. It also checks that a partial update keeps `started_at`, `edition_id` and `progress_pages` (the app sends only changed fields). |
| `testEditionOwnedCalledTwiceIsRecorded` | `edition_owned` adds the edition to the Owned list, and the Owned-list queries find it. Calls it a second time and records whether it **toggles** or is **idempotent** (the recorded note says which). Then un-owns it with `delete_list_book`. |
| `testWishlistCreateFindInsertAndDelete` | Finds or creates the private "Dustjacket Wishlist" (privacy 3), finds it again by name without a second list, adds a specific edition with `insert_list_book` (`edition_id` kept), finds the row, and removes it. Deletes the list only if the test created it. |
| `testPrivateNotesAndPrivacyUpdate` | `update_user_book` with `private_notes` and `privacy_setting_id`; saving notes alone leaves privacy unchanged; an empty string clears the notes; privacy is restored. |

The whole run goes through the app's shared rate limiter (10-token burst, 1 token a second, one token per top-level field), and reads retry a 429, so the suite paces itself.

Reads straight after a write can lag by a few seconds, so the tests poll for up to 20 seconds before deciding.

## After a run

- Copy the recorded observations into `docs/MODERNIZATION.md` ("Needs the user") or a dated results note, with the date and the test account (never the token).
- If a test was interrupted, check the test account on Hardcover for a leftover book, owned edition or wishlist row, and remove it.
- Revoke the token when you no longer need it.
