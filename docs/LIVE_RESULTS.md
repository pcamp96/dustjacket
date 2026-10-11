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
