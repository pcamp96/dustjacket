# Sign in with Hardcover (OAuth): instruction set

Written 2026-10-10. The source is Hardcover's OAuth docs (`hardcover-docs` repo: `src/content/docs/api/OAuth.mdx` and `OAuth/Getting-Started-Device.mdx`), plus the live discovery document at `https://api.hardcover.app/.well-known/oauth-authorization-server`, which was checked on 2026-10-10.

## Registered app (on Patrick's Hardcover account)
- **Client ID:** `c4e6943c-26ad-47ee-be93-7ae30e8e65af`. It's a public client, so there's no secret, and the ID is safe to ship.
- **Client type:** Mobile, desktop, or CLI (public, PKCE only).
- **Redirect URI** (exact match): `dustjacket://oauth/callback`
- **Allowed scopes:** `read:me read:account read:catalog read:library read:journal read:lists read:goals write:library write:reviews write:lists write:goals write:catalog:append offline_access openid`
- **Website:** https://dustjacketapp.com

## Endpoints
Read them from discovery at runtime, falling back to these constants:
- **Authorize:** `https://hardcover.app/oauth2/authorize`
- **Token:** `POST https://api.hardcover.app/oauth2/token`
- **Revoke:** `POST https://api.hardcover.app/oauth2/revoke`
- **Issuer:** `https://api.hardcover.app`

## Protocol requirements (from Hardcover's docs)

**Authorization code with PKCE:**
- PKCE is required: `code_challenge_method=S256`.
- `code_verifier` must have at least 256 bits of entropy (use `SecRandomCopyBytes`, base64url without padding).
- `code_challenge = base64url(SHA256(verifier))`.

**Authorize request:**
- Parameters: `response_type=code`, `client_id`, `redirect_uri`, `scope` (space-separated, required; it is not implied from the app's allowed scopes), `state` (random), `code_challenge`, `code_challenge_method=S256`.
- Request all of the allowed scopes listed above.

**Callback validation:**
- `state` must equal the sent value.
- `iss` must equal `https://api.hardcover.app`. Reject the callback otherwise (mix-up protection).
- Handle the `error`/`error_description` returned on deny.

**Token exchange:**
- Send `POST` form-encoded `grant_type=authorization_code, code, redirect_uri, client_id, code_verifier`.
- The response has `access_token` (`hc_at_…`, valid for 1 week), `refresh_token` (`hc_rt_…`, valid for 6 months), `expires_in`, `scope` and `token_type`.

**Refresh:**
- Send `grant_type=refresh_token, refresh_token, client_id`.
- **Refresh tokens rotate on every use.** Using a refresh token twice, for example by retrying a request that actually succeeded, revokes the whole token chain and forces the user to sign in again. So:
  - Only one refresh may run at a time. Use an actor and coalesce concurrent callers onto one in-flight `Task`.
  - Save the new pair to the Keychain **before** releasing waiters.
  - Never automatically retry a refresh whose outcome is unknown, such as a timeout after the request was sent. On an ambiguous failure, keep the old tokens. If the next refresh attempt gets `invalid_grant`, the session is over: remove the dead credential and ask the user to sign in again, **keeping** queued changes (see "Sign in again" below; this replaced the original clean sign-out on 2026-10-11).
  - Refresh proactively when the access token is within about 5 minutes of expiry.
  - On an API `401`, refresh once and retry the request once.

**Revoke:** on sign-out, call `POST /oauth2/revoke` with `token=<refresh_token>&client_id`, best effort, then clear the Keychain.

**Tokens are opaque strings,** not JWTs. Don't decode them.

## iOS implementation
- **Browser sheet:** use `ASWebAuthenticationSession` with `callbackURLScheme: "dustjacket"`.
  - `prefersEphemeralWebBrowserSession = false` so the existing hardcover.app login is reused.
  - Provide a `presentationContextProvider`, or use SwiftUI's `@Environment(\.webAuthenticationSession)` (iOS 16.4+), which is preferred.
- **URL scheme:** the `dustjacket` scheme probably already exists for deep links (check `CFBundleURLTypes`). OAuth callbacks come back through the auth session, not `onOpenURL`, but make sure the deep-link router ignores `dustjacket://oauth/*`.
- **New code goes in `Services/`:**
  - `HardcoverOAuth` (config, PKCE, URL building, callback parsing and validation, token exchange and refresh, revoke): pure and unit-testable, with an injected `URLSession`/transport.
  - `AuthSession` actor: holds the current credential, handles single-flight refresh, and persists to the Keychain.
  - The Keychain stores a `Credential` Codable: either an OAuth credential (access, refresh, expiry, scopes) or a personal access token.
  - **Migration:** an existing stored PAT keeps working as a `.personalToken` credential until Hardcover rejects it, then the sign-in-again prompt appears. The app has no way to enter a new PAT.
- **Networking:** `GraphQLClient`'s token provider becomes async and asks `AuthSession` for a valid bearer token. On `401`, refresh once and retry once (OAuth only). For a PAT, or a second `401` after the refresh, the session needs signing in again.
- **Background callers** (App Intents, widget refresh, the mutation queue) must use the same `AuthSession`. Do not use separate refresh logic, or rotation will break. If an extension process needs API access, it must not refresh tokens itself. Keep API calls in the app process; intents run in-app.
- **Sign-in screen:**
  - Primary button: "Sign in with Hardcover", using `.buttonStyle(.glassProminent)` or the system prominent style.
  - No personal-access-token option, in any build configuration (removed 2026-10-11 at the user's request; the app will be distributed).
  - Show progress and clear errors (cancelled, denied, network, invalid state/iss).
- **Sign-out:** revoke, clear the Keychain, then run the existing `SessionCleanup`.
- **Tests** (mock transport):
  - PKCE challenge correctness against the RFC 7636 test vector.
  - Authorize URL parameters.
  - Callback validation: wrong state, wrong `iss`, error response.
  - Token exchange and refresh decoding.
  - Single-flight refresh: N concurrent callers produce 1 network refresh.
  - Rotation: the new refresh token is persisted before use.
  - `invalid_grant` ends the session without signing out (queued changes kept).
  - `401` leads to one refresh and one retry.
  - PAT credential migration.

## Verification the human does
- On the device: sign in with Hardcover, approve, and land in the app signed in.
- Check that "Dustjacket" appears under Authorized Apps on hardcover.app.
- Sign out, and confirm the session disappears from Authorized Apps.

## Implementation status (2026-10-10)
- [x] `Services/HardcoverOAuth.swift`: discovery (falls back to the constants above if discovery fails or names another issuer), PKCE S256 with a 256-bit `SecRandomCopyBytes` verifier, authorize URL with all allowed scopes, callback validation (`state` in constant time, then `iss`, then `error`/`error_description`, then `code`), token exchange, refresh and revoke over an injected `HTTPTransport`.
- [x] `Services/AuthSession.swift`: one `AuthSession` actor (`AuthSession.shared`) holding a Keychain-stored `Credential` (`.oauth(access, refresh, expiry, scopes)` or `.personalToken`). Single-flight refresh: concurrent callers wait on one `Task`, and the new pair is saved to the Keychain before any waiter gets it. Proactive refresh within 5 minutes of expiry. An ambiguous refresh (timeout, 5xx, unreadable 200, Keychain write failure) keeps the old pair and is not retried for 30 s; a refresh that never reached Hardcover can be tried again at once. `invalid_grant` clears the dead credential and asks the user to sign in again (superseded on 2026-10-11, see "Sign in again"; it used to sign out). A sign-out or new sign-in while a refresh is in flight discards that refresh's result.
- [x] Migration: an old bare-token Keychain item (`hardcover_bearer_token`) is read as `.personalToken`, saved as the new credential item and the old item removed.
- [x] `GraphQLClient` asks the session for a valid token on every request. On `401` (or Hasura `invalid-jwt`) it refreshes once and retries once (OAuth only, writes included, since a rejected token means the request did not run). A personal token's `401` (or a second `401` after a refresh) ends the session: see "Sign in again".
- [x] Every API caller shares the one session: `AppEnvironment`'s client is used by the UI, the offline queue and App Intents (intents now check the signed-in flag, not the Keychain). The only other clients are the account check for a sign-in-again (`TokenReplacement.validate`, a fixed token, never refreshes) and the live test harness, which use a fixed token and never refresh. The widget extension makes no API calls.
- [x] Sign-in screen: "Sign in with Hardcover" (`.glassProminent`) through SwiftUI's `webAuthenticationSession` environment with `preferredBrowserSession: .shared` (not ephemeral). Cancel is silent; denied, unverifiable (state/iss), network and other errors are shown.
- [x] Sign-out from Settings revokes the refresh token (best effort), clears the Keychain, then runs `SessionCleanup`.
- [x] Deep links: `DustjacketDeepLink.isOAuthCallback` and `onOpenURL` ignore `dustjacket://oauth/*`.
- [x] Tests (`DustjacketTests/OAuthTests.swift`, mock transport): RFC 7636 Appendix B vector, verifier size, authorize URL parameters, callback state/iss/error handling, exchange and refresh decoding, error mapping (live shape `400 {"error":"invalid_grant"}`), 10 concurrent callers produce 1 refresh, rotated refresh token persisted before use and used next, `invalid_grant` ends the session, ambiguous refresh not retried, `401` produces one refresh and one retry (and a second `401` is final), PAT `401` does not refresh, revoke on sign-out, PAT migration and Keychain round trip, deep-link router, queue classification.
- Checked live without credentials: discovery returns the endpoints above, `authorization_response_iss_parameter_supported: true`, `code_challenge_methods_supported: ["S256"]`; the token endpoint answers an invalid code or refresh token with `400 {"error":"invalid_grant"}`; revoke answers `200` with an empty body for an unknown token.
- ~~Trade-off: on `invalid_grant` the clean sign-out drops queued writes.~~ Fixed 2026-10-11 by "Sign in again" below.
- [ ] Human, on device: sign in with Hardcover, approve, land in the app signed in; check "Dustjacket" under Authorized Apps on hardcover.app; sign out and confirm the session disappears there.

## Sign in again and OAuth-only sign-in (2026-10-11)
- **OAuth only.** The sign-in screen offers only "Sign in with Hardcover", in every build configuration. The personal-access-token entry, the token help sheet and the Replace Token sheet are removed. No token or key is embedded in the app; the client ID is a public identifier (no secret). The live test target still reads its own token from `DJ_LIVE_TOKEN_FILE` and never uses the sign-in screen.
- **A stored PAT keeps working.** `KeychainCredentialStore` still reads an old bare-token item or a `.personalToken` credential, so existing installs stay signed in until Hardcover rejects the token.
- **When the session ends** (`invalid_grant` on refresh, a second `401` after the one refresh and retry, or a PAT's `401`): `AuthSession` removes the dead credential (revoking an unused OAuth refresh token, best effort) and calls its handler. `SessionReauthentication.markRequired()` pauses the queue and persists the pause (`sessionReauthenticationRequired` in UserDefaults), so it survives a relaunch. Nothing is signed out: the cached library, every queued change and the signed-in account id are kept. `GraphQLClient` reports the final rejection through `BearerTokenProvider.tokenRejected`; a rejection of a token that is no longer the stored one is ignored.
- **Prompt:** a persistent, non-blocking banner above every tab ("Your Hardcover session expired. Sign in again to sync N changes.") with "Sign in with Hardcover", a toolbar item, and the same action in the Sync sheet and Settings.
- **Same account only.** The browser step is the normal PKCE flow. The code is exchanged without storing (`AuthSession.exchange`), `me { id username }` is read with the new access token through a fixed-token client, and only if the id equals the stored `signedInUserId` is the credential stored (`AuthSession.signIn`, which bumps the epoch and cancels any refresh in flight), the pause cleared and the queue drained. A different account is refused, its refresh token revoked, and the user is offered "Sign Out and Discard N Changes" (with a second confirmation). An install that never recorded its account id asks the user to confirm the account first. The rotation rules above are unchanged: the exchange is not a refresh, nothing is stored before the account check, and every caller still uses `AuthSession.shared`.
- **Intents and widgets while paused:** write intents still queue the change and their reply adds "It will sync to Hardcover after you sign in again in Dustjacket." Widgets keep showing the local snapshot, which includes the queued changes.
- **Tests:** `DustjacketTests/SessionReauthenticationTests.swift` (pause keeps rows, pause survives relaunch, rejected write shows the prompt, same/different/unknown account, failed account check revokes, second `401` after refresh ends the session with one refresh and a revoke, PAT `401` asks for OAuth, stale rejection ignored, exchange stores nothing).
- [ ] Human, on device: let a session expire (or revoke Dustjacket under Authorized Apps on hardcover.app), make a change offline or online, confirm the banner and that the change is kept; sign in again with the same account and confirm the change syncs; try a different account and confirm it is refused.
