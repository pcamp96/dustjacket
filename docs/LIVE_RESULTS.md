# Live Hardcover API results

These are observations from manual live calls on 2026-10-10, using Patrick's main account and a personal access token (user 89437).

## `edition_owned(id:)` is idempotent, not a toggle
- **First call** on edition 30402188 ("Four: The Transfer", ebook) returned `list_book` 9982400 on the Owned list (385501).
- **Second call** on the same edition returned the **same** `list_book` id, and the edition stayed owned (Owned list `books_count` 1).
- **Un-owning** with `delete_list_book(id: 9982400)` worked, and the Owned list returned to 0. State is restored.
- **Implication:** calling it again is safe, so duplicate or retried calls cannot un-own anything. Guards against duplicate calls are still good hygiene but are not safety-critical.

## Reads lag briefly after writes
- Immediately after the first `edition_owned` call succeeded, a read of the Owned list still showed 0 entries. A read a few seconds later showed it.
- **Implication:** don't let a server refresh straight after a write overwrite optimistic local state. Keep pending or recently confirmed writes authoritative until the server reflects them, or delay the reconciling refresh.

## `user_books.owned` / `owned_copies` do NOT reflect the Owned list
- They stayed `false`/`0` for more than 40 seconds while the edition was on the Owned list.
- **Implication:** the source of truth for ownership is the Owned list (`lists` slug `owned`, `list_books.edition_id`). Never derive ownership from `user_books.owned`.

## `edition_format` is often an empty string
- 3 of 5 sampled library editions had `edition_format: ""`.
- **Implication:** format detection must fall back to `reading_format_id` and `physical_format`, and treat `""` as unknown.

## `_like`, `_ilike` and similar filters are rejected
- They return `403 "ilike and related operations are not permitted on this server."`
- Match by `_eq` (for example a list `slug`) and filter in code. The app currently uses no `_like` filters.

## Account snapshot (for the migration)
- **Owned list:** id 385501, 0 entries.
- **Library:** 14 user_books.
- **`[DJ]` lists** (all public, `privacy_setting_id` 1):

  | List | Entries |
  | --- | --- |
  | Owned · eBook | 7 |
  | Owned · Audiobook | 7 |
  | Owned · Hardback | 10 |
  | Owned · Paperback | 7 |
  | Want · Hardback | 4 |
  | Want · Paperback | 0 |
  | Want · eBook | 1 |
  | Want · Audiobook | 1 |

## Rate limits (checked live 2026-10-10)
- Every response carries `RateLimit: "Free";r=<left>;t=<seconds to next token>, "daily";r=<left>;t=<seconds to reset>`, `RateLimit-Policy: "Free";q=60;w=60;burst=10, "daily";q=5000;w=86400`, `X-RateLimit-Remaining` and `X-RateLimit-Daily-Remaining`.
- **Cost is per top-level field.** `{ a: me {id} b: me {id} c: me {id} }` took 3 tokens. Fields nested under one `me` cost 1 in total, so the app's full library load now asks for the first page of `user_books`, the Owned list and the wishlist under a single `me` (1 token instead of 3).
- Eight `__type` introspection fields left the bucket at 9 of 10, so introspection appears to be charged as one (or not at all).
- Back-to-back `{ me { id } }` requests ran the bucket from 6 to 0, then returned **429** with `Retry-After: 1` and the body `{"error":"Too Many Requests","message":"API rate limit exceeded for tier 'Free'. Try again in 1 seconds."}`. The 429 did not reduce the daily count.
- A request with 11 top-level fields returned **403** with `{"errors": ["request_exceeds_capacity"], "message": "This request has 11 top-level fields, which exceeds your tier's burst capacity of 10. Split it into smaller requests."}`. Note that `errors` is an array of strings here, not GraphQL error objects.
- **App changes:** `HardcoverRateLimiter` (GCRA token bucket, capacity 10, 1 token/s, cost = top-level fields, synced to `X-RateLimit-Remaining`, shared by every client in the process); reads retry a 429 up to 3 attempts honoring `Retry-After` (else exponential backoff with jitter); writes surface `rateLimited`, which the queue treats as transient (not applied); 403 `request_exceeds_capacity` (or a local cost above 10) is `requestExceedsCapacity` and permanent.

## Schema drift (live introspection, 2026-10-10)
`docs/reference/hardcover-schema.graphql` is a snapshot and differs from the live server. Checked by introspecting every type the app filters, orders, selects or sends, then running the read-only live suite.
- **`goals_order_by` has no `created_at`.** `me.goals(order_by: { created_at: desc })` failed with `field 'created_at' not found in type: 'goals_order_by'` (the snapshot does not list it either). Goals now order by `{ id: desc }` (newest first).
- **`user_books` has no `reading_format_id`** (the snapshot lists it). The book detail query selected it, so the detail screen, `getBookDetails` and every queue write that checks the server first (`fetchUserBookDetail`) failed live with `field 'reading_format_id' not found in type: 'user_books'`. Removed from the selection and the model; the reading format comes from the edition.
- **`delete_goals_by_pk` does not exist live.** The mutation root has `delete_goal(id:) -> GoalIdType { id errors goal }` (plus `insert_goal`, `update_goal`, `update_goal_progress`). Deleting a goal now uses `delete_goal`; `errors` are surfaced.
- **`DatesReadInput` has no `reading_format_id`** live (it has `action`, `action_at`, `edition_id`, `finished_at`, `finished_at_precision`, `id`, `progress_pages`, `progress_seconds`, `started_at`). The app never set it, but it was removed from `HardcoverReadInput` so it cannot be sent.
- Confirmed present live: every other `order_by`/`where` field the app uses (`user_books.created_at`, `user_book_reads.finished_at`/`id`, `reading_journals.created_at`, `lists.created_at`/`privacy_setting_id`/`followers_count`/`likes_count`/`slug`/`name`, `list_books.position`/`edition_id`/`book_id`, `editions.users_count`/`isbn_13`/`isbn_10`/`book_id`, `book_series.position`/`series_id`), the selected fields of `goals`, `user_books`, `user_book_reads`, `lists`, `list_books`, `editions`, `books`, `book_series`, the query roots (`me`, `search`, `editions`, `books`, `books_trending`, `lists`, `book_series`, `platforms`), and the inputs and return types of every mutation the app sends (`UserBookCreateInput`, `UserBookUpdateInput`, `ListBookInput`, `ListInput`, `GoalInput`, `ReadingJournalCreateType`, `CreateBookFromPlatformInput`, `UserBookIdType`, `UserBookReadIdType`, `UserBookDeleteType`, `ListBookIdType`, `ListBookDeleteType`, `ListIdType`, `ListDeleteType`, `GoalIdType`, `ReadingJournalOutput`, `NewBookIdType`).
- Mutations were checked by introspection only. They were not executed (no live write tests were run).

## Live read-only suite (2026-10-10, after the rate-limit, drift and OAuth changes)
- `LiveReadTests`: 16 tests, 0 failures, about 28 s, run back to back through the shared rate limiter with no 429 failures. The suite was run with a personal access token (main account, read-only). Live write tests were not run.
- The first run of the five new read tests found the `user_books.reading_format_id` drift above (2 failures: detail and series); fixed in app code, not by changing the tests.

## Hardcover manages reads itself when the status changes (live, 2026-10-11)
This was tested with a temporary entry that was Private from the start (`insert_user_book` with `privacy_setting_id: 3`), then deleted. Each change was made with `update_user_book(status_id:)` alone, with no read mutations.

| Change | Server effect on `user_book_reads` and the entry |
| --- | --- |
| insert with status 1 | no read |
| 1 → 2 (Reading) | **creates an open read**: `started_at` = today, `progress_pages` null. Sets `first_started_reading_date`. |
| 2 → 3 (Read) | **finishes the open read**: `finished_at` = today and **`progress_pages` = the full page count** (365). `read_count` becomes 1 and `last_read_date` is set. |
| 3 → 2 (re-read) | **creates a new open read**. The finished one is kept. |
| 2 → 4 (Paused) | no change; the read stays open |
| 4 → 2 (resume) | no change; the same open read is reused, with no new one |
| 2 → 5 (DNF) | no change; the read **stays open**. `read_count` showed 0. |
| 5 → 1 | no change |

Also, inserting an entry directly with status 2 creates an open read. The first live write-test run inserted with status 2 and then called `insert_user_book_read`, which left **two open reads**.

**Implication for the app:**
- Never insert a read when starting, re-reading, or resuming. Never write `finished_at` when finishing.
- Change the status, then adopt the read the server created: fetch it, with retries for read lag.
- Progress updates go to that open read.
- `insert_user_book_read` is only for adding a past read in read history, or for logging progress on a book with status 2 that has no open read.

## A rating changes the status; a review does not (live, 2026-10-11)
These were tested on temporary entries that were Private from creation, then deleted.

| Status when `update_user_book(rating:)` is sent | Server effect |
| --- | --- |
| 1 Want to Read | **status becomes 3 (Read)**. The mutation's reply already shows status 3. |
| 2 Currently Reading | **status becomes 3, and the open read is finished** (`finished_at` = today, `progress_pages` = the full page count, `read_count` 1) |
| 4 Paused | no change |
| 5 DNF | no change |

- Clearing the rating (`rating: null`) does **not** change the status back.
- Saving `review_slate` does **not** change the status in either 1 or 2, and creates no read.
- `review_raw` joins slate paragraphs with a blank line: two paragraphs `"Probe one."` and `"Probe two."` are stored as `"Probe one.\n\nProbe two."`. Text typed with single newlines therefore reads back with double newlines when taken from `review_raw`.
- Several quick status changes (`2 → 3 → 1`, and `2 → 3 → 4 → 5 → 6 → 1`) all stuck at the final value, so there is no race there. In the live write test, the "final status 3 instead of 1" came from the **rating** step that followed, not from the status changes.

**What the app does with this (2026-10-11):** rating a Want to Read or Currently Reading book asks first ("Rating marks this book as Read", plus "and finishes your current read" for Currently Reading), then queues one `update_user_book` with the rating **and** `status_id: 3`, so the queue keeps it in order with the book's other status and progress writes, reloads keep the local status, and the read adoption records the finished read as closed. Locally the book becomes Read at once and its open read is closed with progress = page count (Home, widgets and stats follow). A rating-only row from an older build that comes back with status 3 also closes the open read. Reviews map blank-line-separated blocks to slate paragraphs, matching `review_raw`, so the editor, the slate and `review_raw` read back the same text. Sending rating and status together on a Currently Reading book has not been run live yet (`testAppRatingOfACurrentlyReadingBookFinishesTheOneRead`).
