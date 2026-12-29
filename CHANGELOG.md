# K9OGate Swift SDK — Changelog

## 1.6.0

### Upgrading from 1.5

- The platform's address is now `api.k9o.dev`. The old address, `api.k9o.io`, has been switched off, so earlier versions cannot connect on their default address: upgrade, or set the base URL to `https://api.k9o.dev` (your organization's own address is `https://<org>.api.k9o.dev`). Change any `k9o.io` address in your configuration, network allow-lists and content security policies too.
- Upgrade the gateway first or together: the wire JSON is snake_case, this release needs a gateway of the same generation, and the gateway refuses the old camelCase spellings (400 `K9O_RETIRED_WIRE_KEY`).
- Session values your app saved with `JSONEncoder` under the old keys do not decode with this release.

### Breaking (names and ids in requests)

- Names and ids are always escaped in request addresses, and a name that is only dots is refused.

### Breaking

- The gateway's JSON is now snake_case and it refuses the old camelCase spellings (400 `K9O_RETIRED_WIRE_KEY`), so this release needs a gateway of the same generation. Swift names are unchanged; the client sends and reads the new names.
- `K9OEndUser`, `K9OSession`, `K9ORefreshResult` and the other `Codable` models encode and decode snake_case keys. A value your app saved with `JSONEncoder` under the old keys does not decode.

### Fixed (regional address)

- When your organization or its project is in another region, the gateway answers `421 K9O_WRONG_REGION` with the regional address. The client now remembers that address and, for a call that is safe to repeat (`GET`, `HEAD`, `PUT`, `DELETE`), sends it there once. Any other call fails with `K9O_WRONG_REGION`, and the next one goes to the right address. The address is used only if it is your organization's own regional address, over https; a call that carries a step-up proof is never sent again, and a `421` from an extension, a function, an MCP server or a model is left alone. When the answer gives no address, the call fails with `K9O_WRONG_REGION`: nothing is remembered or sent again.
- A `429` or a `5xx` answer to the regional address lookup is no longer remembered: that call uses the address you configured, and the next one asks again. Before, one such answer kept the client on the short address (`https://<org>.api.<domain>`), where calls with credentials are refused, until a new client was created.

### Added

- The `sdk-swift` package has a third library, `K9OVault`: a project's secrets, for project members.
- `mfa.methods.rename(methodId:label:bearerToken:)` (`PATCH /@<project>/gate/mfa/methods/<methodId>`): rename a second factor; label documentation for authenticator enrolment and passkey registration now states the current rules and defaults.
- `signUp(email:password:displayName:)`, `email.verify(email:code:password:)`, `passwordless.requestOtp(email:purpose:)` and `passwordless.verifyOtp(email:code:purpose:)` (`POST /@<project>/gate/{signup,email/verify,otp/request,otp/verify}`, no bearer token): native sign-up, address confirmation and one-time passcode sign-in, with the names, shapes and routes of `@k9o/gate`. `signUp` returns `K9OSignUpResult` (the `user`, never a session; a held address answers like a new one) and stores nothing. `email.verify` checks `email` (3 to 254 UTF-16 code units with an `@`), `code` (six ASCII digits) and `password` (1 to 1,024 UTF-16 code units) in that order before sending and refuses with `K9OGateError.invalidField` (code `K9O_INVALID_FIELD_VALUE`; reasons `email_invalid`, `code_format`, `password_length`). `requestOtp` and `verifyOtp` find the person's region first, like `signIn`; `verifyOtp` stores the refresh token of a `session` answer and returns an `mfa` challenge, with no session and nothing stored, for `mfa.challenge`. An answer with both a `session` and an `mfa` throws `K9OGateError.decoding`. No error carries the password or the code, and `K9ORequestOtpResult` prints `debugCode` as `<redacted>`. New types: `K9OSignUpResult`, `K9OVerifyEmailResult`, `K9OOtpPurpose`, `K9ORequestOtpResult`, `K9OVerifyOtpResult`, `GateEmail`, `GatePasswordless`. The tests run a shared contract fixture (`Tests/K9OGateTests/Fixtures/native-auth-contract.json`).
- `passwordless.requestNativeMagicLink(email:clientId:redirectUri:store:)`, `passwordless.completeNativeMagicLink(url:clientId:store:)` and `passwordless.parseNativeMagicLinkUrl(_:)` (`POST /@<project>/gate/magic-link/native/{send,redeem}`, no bearer token): sign in with an emailed link that only the app and device that asked for it can finish, with the names, shapes and rules of `@k9o/gate`. A request makes a fresh verifier (32 bytes from `SecRandomCopyBytes`, base64url, 43 characters), puts it in the `NativeMagicLinkStore` you pass, and sends only its `S256` challenge; the verifier is deleted again if the send fails. The store keeps one `NativeMagicLinkEntry` (`verifier` and `origin`: the origin the request went to, the located region or the configured base) as a single item, and the link is redeemed at that origin with no locate step; the origin is never read from the link, a stored origin that is not the base or an allowed regional host in canonical form counts as no verifier (deleted, `.verifierMissing`, no request), and that origin is remembered as the session's refresh origin. `KeychainNativeMagicLinkStore` writes one Keychain item with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. The token is read only from the URL fragment (`#t=<token>`). A link with no stored verifier returns `.verifierMissing` and makes no gateway call; an unusable link returns `.malformedLink`. The verifier is deleted when the gateway answers or refuses with a 4xx other than 429, and kept on a lost connection, 5xx or 429. A `session` answer is stored like `signIn`'s; an `mfa` answer is returned for `mfa.challenge`. No error, `description` or `dump` carries the token, verifier, challenge or opened URL. New types: `NativeMagicLinkStore`, `NativeMagicLinkEntry`, `KeychainNativeMagicLinkStore`, `MemoryNativeMagicLinkStore` (tests only), `K9ORequestMagicLinkResult`, `K9ONativeMagicLinkRedeemed`, `K9ONativeMagicLinkCompletion`, `K9ONativeMagicLinkParseResult`. The tests run the `magicLink` section of the shared contract fixture.
- `mfa.challenge(challengeId:code:resident:)` and `mfa.challenge(_:code:)`: returns `K9OMfaChallengeResult` (`session`; the refresh token is not stored). Finishes a sign-in that answered `mfa`, from any door, with the person's current authenticator code, sent to `resident.origin` (`POST /@<project>/gate/mfa/challenge`, no bearer token). The origin is checked before the code is sent: `https`, no port, path, query or user info, and a regional gateway host of the same organization with the region code in `resident.region`. Any other origin, a `challengeId` outside 16 to 128 characters or a `code` outside 4 to 10 is refused with `K9OGateError.invalidField` before any request. No error carries the code or the challenge id.
- `K9OOAuthClient`: end-user sign-in through the project's Gate host, OAuth 2.0 authorization code with PKCE (S256 only, `state` and `iss` checked on the callback, no `scope`). `signIn`, `getSession`, `getAccessToken`, `refresh` and `signOut`; refresh is single-flight, the rotated refresh token is saved before the call returns, a 429 is waited out and retried with the same token, and a 5xx, timeout or lost connection throws `K9OOAuthError.refreshUncertain` without sending the old token again. Every access token is verified (signature against the project's key set for `EdDSA`, `ES256` and `RS256`, `iss` against the region API issuer, `aud`, `exp`, `app_id`) and no redirect is followed from the token or revoke endpoint. You pass the browser (`K9OOAuthBrowsers.webAuthenticationSession(presentationAnchor:ephemeral:)` is one built on `ASWebAuthenticationSession`) and the store (`K9OOAuthTokenStore`; `KeychainTokenStore.forOAuth()` is the Keychain); there is no default of either. No error, `description` or `dump` carries a code, verifier, state or token. New types: `K9OOAuthClient`, `K9OOAuthSession`, `K9OOAuthGrant`, `K9OOAuthError`, `K9OOAuthBrowser`, `K9OOAuthTokenStore`, `K9OOAuthServerMetadata`.
- `devices.register(_:bearerToken:)`, `devices.refresh(deviceId:token:bearerToken:)`, `devices.remove(deviceId:bearerToken:)` and `devices.list(bearerToken:)` (`POST`, `PUT`, `DELETE` and `GET /@<project>/messaging/devices[/<deviceId>]`): the signed-in end user registers, refreshes, removes and lists their own push devices, with their access token. `app`, `platform`, `service`, `token` and `environment` are checked against the gateway's rules before sending, and an empty, over-long, `.` or `..` id (also as `%2e`) is refused with the new `K9OGateError.invalidField(field:reason:)` (code `K9O_INVALID_FIELD_VALUE`); no error these calls throw carries the push token or the bearer token, and `K9ORegisterDeviceInput` prints its token as `<redacted>`. These routes answer only at the project's home region: the one `308` the gateway sends is followed once, to the same organization's regional gateway host over https for the same path, with the credential and body; any other redirect is refused with `K9OGateError.redirectRefused`. New types: `GateDevices`, `K9ORegisterDeviceInput`, `K9ODevice`, `K9ORemovedDevice`, `K9OPushPlatform`, `K9OPushService`, `K9OPushEnvironment`.
- A plain `http://` address to a host that is not loopback is refused at construction (`K9OGateConfigError.insecureBaseURL`, code `K9O_INVALID_BASE_URL`). `allowInsecureHttp: true`, or `K9O_ALLOW_INSECURE_HTTP=1` or `true`, opts in for an internal or air-gapped install and prints one warning per host. The opt-in is never stored.
- Redirects are followed by the client under a policy: a downgrade to http, a `Location` with a user name or password, and a request body sent to another origin throw `K9OGateError.redirectRefused` (`K9O_REDIRECT_REFUSED`); a hop to another origin drops every header except an allow-list.
- Push devices: an `apns` token is checked as even-length hex of 64 to 200 characters (it was exactly 64), and sent as given; the `fcm` rule is unchanged. A refresh accepts a token that fits either rule.

### Security

- `K9OOAuthClient` refuses an access token checked against an Ed25519 public key of small order (`invalidSignature`), for which one signature can verify for any token. CryptoKit accepts such a key, so the client accepted the token when the key set carried one. A wrong signature or key length, a key or R that is not the canonical encoding of a curve point, and an S that is not below the group order are refused by the same check, before CryptoKit is asked.
- `K9OOAuthClient` refuses an `RS256` access token whose signature, read as a number, is zero or not below the key's modulus (`invalidSignature`), before the Security framework is asked. Security's verifier accepts a signature that is not below the modulus, so a genuine token was also accepted with its signature in a second encoding. Such a token carries the same header and claims: it is not a forgery.
- `K9OOAuthClient` refuses an RSA key of 2041 to 2047 bits as too short. It counted the modulus in bytes, so it took these for 2048-bit keys.

### Changed

- Access-token app claim is `app_id`; the camelCase `appId` is not read, and a token that carries only `appId` is refused as an app mismatch.
- `GateClient.init(orgBaseURL:…)` throws, and `urlSession` is optional: the default is an ephemeral session that reports redirects instead of following them.

### Fixed

- A `urlSession` you pass to `GateClient`, `K9OOAuthClient` or `fetchAuthorizationServerMetadata` can no longer follow a redirect around the policy: every request carries a per-task delegate that hands each redirect back to the client, so nothing (bearer token, password, refresh token or form body) is sent to another origin. Before, a session that followed redirects sent the request on and the answer was refused only after the hop.

- `mfa.methods.delete(methodId:bearerToken:)` no longer takes `code` and sends no request body; the route declares none, and the gateway refuses an undeclared key (400, reason `unknown_field`).
- `mfa.methods.delete` percent-encodes `methodId` as one path segment, like `rename`; an id with `/`, `?`, `#` or a space no longer changes the request path.

## 1.5.2

### Changed

- README: Architecture at a glance, illustrations, and the package table lists only the packages for that SDK.

## 1.5.0

### Fixed

- Calls made against the short address (`https://<org>.api.k9o.io`) no longer fail with 400 `K9O_INVALID_REQUEST_SHAPE`, so sign-in, refresh and sign-out work with it. The client learns your region once with a request that carries no credentials, then sends every call to the regional host. A regional address is used as given.

### Added

- The end-user flows beyond password sign-in, as the wire layer: `passkeys.register.begin` and `finish`, `passkeys.signIn.begin` and `finish`, `mfa.totp.enroll` and `confirm`, `mfa.methods.list(bearerToken:)` and `mfa.methods.delete(methodId:code:bearerToken:)`, `passwordReset.request` and `redeem`, `invitations.redeem`, and `verifySession(token:bearerToken:)`. The passkey calls carry WebAuthn options and credentials as `K9OJSON` and do not call the platform's passkey API.
- `orgSlug` on `GateClient`: `try GateClient(orgSlug: "acme", projectSlug: ...)` uses `https://acme.api.k9o.io`, and `orgBaseURL` becomes optional alongside it. A full organization address or a custom domain is used as given. With neither, construction throws `K9OGateConfigError.invalidBaseURL`; a malformed slug throws `K9OGateConfigError.invalidFieldValue`. `K9OGateConfigError` exposes `code` (`K9O_INVALID_BASE_URL` or `K9O_INVALID_FIELD_VALUE`), `message` and `context` (`["field": "baseUrl"]` or `["field": "orgSlug", "slug": ...]`).
- `signIn` first asks the project which region holds the email (one extra request with only the email) and sends the password to that region's host, if it is a region host of your own organization and apex; otherwise to the base URL. If the project's locate step answers 404, the client uses the base address. `refreshToken` and `signOut` go to the region that issued the session.
- `K9OGateError.rateLimited` and `K9OGateError.regionUnavailable`, thrown when that step answers `429` or `503`. Nothing is retried and no password is sent.
- `probeTransport` option on `GateClient` for the region request.
- `K9OGateError` accessors `code` (the `K9O_*` wire code, including codes the SDK does not name), `recommendation`, `retryAfterSec`, `requestId`, `statusCode` and `publicMessage` (a fixed sentence by status class, safe to show to users). `requestId` is the value of the `x-k9o-request-id` response header; the cases that come from a gateway response carry it as an associated value (`requestId: String?`), so `.unauthenticated`, `.forbidden`, `.invalidCredentials`, `.rateLimited`, `.regionUnavailable` and `.unknown` now take a `requestId` payload. This is a source-breaking change to pattern matches on those cases.
- `errors` option on `GateClient`, a `K9OGateErrorMode`: `.full` (default) or `.redacted`, which drops an unknown code, its body and its recommendation, and keeps the status and any retry wait.

## 1.4.0 — 2026-10-26

### Changed

- README description.

## 1.3.0 — 2026-10-26

### Changed

- `refreshToken(refreshToken:)` takes only the refresh token and returns a `K9ORefreshResult` with `accessToken` and `expiresAt`.
- `refreshToken` no longer replaces the stored refresh token. The gateway does not rotate it.
- `signOut(refreshToken:)` returns a `Bool`: `true` when a live session was revoked.
- `customClaims` returns the flat `ext.<namespace>.<name>` keys of the token.
- Response fields are read as the gateway sends them (camelCase).

### Removed

- The `projectHint` argument of `refreshToken`. The gateway rejects it.

### Added

- `K9ORefreshResult`.
- `K9OAccessToken.customClaim(namespace:name:)` reads one custom claim.


## 1.2.0 — 2026-10-25

- The README now introduces the Kilimanjaro building blocks (Keep, Pulse, Gate, Kibo). No change to the public API.

## 1.1.1 — 2026-10-25

- Documentation links corrected: the documentation hub is https://docs.kilimanjaro.dev,
  with the website, platform API and console listed in a Links section.
  Package metadata points at the same places.

## 1.1.0 — 2026-10-25

- Documentation rewritten with runnable examples and expected output; internal cross-references removed from the published sources.
  No change to the public API.

## 1.0.0 — 2026-10-23

First public release. See the README for the full API overview.
