# K9OGate

Official Swift SDK for [Kilimanjaro](#166-about-kilimanjaro) Gate.
Sign users in from your Swift app with Gate: sign in, refresh the session and sign out, with the refresh token kept in the platform's secure storage.
A Gate token also scopes each data request to the signed-in user.

## Contents

**A. Get started**

1. [Links](#1-links)
2. [Install](#2-install)
3. [Choose the right package](#3-choose-the-right-package)
4. [Requirements](#4-requirements)
5. [Quick start](#5-quick-start)

**B. Sessions**

6. [Refresh and sign out](#6-refresh-and-sign-out)
7. [Session lifetime](#7-session-lifetime)
8. [Keychain storage](#8-keychain-storage)
9. [Passkeys, authenticator apps, password reset and invitations](#9-passkeys-authenticator-apps-password-reset-and-invitations)
10. [Sign-up and one-time codes](#10-sign-up-and-one-time-codes)
11. [Sign in through the Gate host (OAuth)](#11-sign-in-through-the-gate-host-oauth)

**C. Use the token**

12. [Read token claims](#12-read-token-claims)
13. [K9OCore](#13-k9ocore)
14. [Push devices](#14-push-devices)

**D. Troubleshoot**

15. [Handle errors](#15-handle-errors)

**E. Reference**

16. [Appendix](#16-appendix)
    - 16.1 [Client options](#161-client-options)
    - 16.2 [Error fields](#162-error-fields)
    - 16.3 [Methods](#163-methods)
    - 16.4 [Types](#164-types)
    - 16.5 [Related packages](#165-related-packages)
    - 16.6 [About Kilimanjaro](#166-about-kilimanjaro)
17. [License](#17-license)

## A. Get started

### 1. Links

- Website: <https://kilimanjaro.dev>
- Documentation / Developer Hub: <https://docs.kilimanjaro.dev>
- Open source
  - Platform: <https://github.com/k9o-platform>
  - Community: <https://github.com/k9o-community>

[↑ Back to Contents](#contents)

### 2. Install

Add the package with Swift Package Manager.

```swift
dependencies: [
    .package(url: "https://github.com/k9o-platform/sdk-swift.git", from: "1.6.0"),
],
targets: [
    .target(
        name: "MyApp",
        dependencies: [
            .product(name: "K9OGate", package: "sdk-swift"),
        ]
    ),
]
```

The package has three libraries: `K9OGate`, `K9OCore` and `K9OVault`. Add only the ones you use. `K9OVault` has its own guide in `docs/K9OVault.md`.

In Xcode, choose File > Add Package Dependencies and enter the same URL.

[↑ Back to Contents](#contents)

### 3. Choose the right package

| Package | Use it when you are… | Registry | Source |
| --- | --- | --- | --- |
| `K9OCore` | Calling the platform from an iOS or macOS app as a signed-in user. | Swift Package Manager (resolves from the repository) | [sdk-swift](https://github.com/k9o-platform/sdk-swift) |
| `K9OGate` | Signing users in: sign in, refresh and sign out, with the refresh token kept in the Keychain. | Swift Package Manager (resolves from the repository) | [sdk-swift](https://github.com/k9o-platform/sdk-swift) |
| `K9OVault` | Storing, listing and revealing a project's secrets as a member of the project. | Swift Package Manager (resolves from the repository) | [sdk-swift](https://github.com/k9o-platform/sdk-swift) |
| `K9OKibo` | Encrypting and decrypting on the device with a key in your own KMS. | Swift Package Manager (resolves from the repository) | [sdk-kibo-swift](https://github.com/k9o-platform/sdk-kibo-swift) |
| `K9OBarbican` | Checking model input and redacting model output on the device. | Swift Package Manager (resolves from the repository) | [sdk-barbican-swift](https://github.com/k9o-platform/sdk-barbican-swift) |

[↑ Back to Contents](#contents)

### 4. Requirements

- iOS 15 or later, or macOS 12 or later
- Swift 5.9 or later
- No third-party dependencies

[↑ Back to Contents](#contents)

### 5. Quick start

The examples sign in an end user of a project called `tasks-app`, which belongs to the organization `acme`.

```swift
import K9OGate

let orgURL = URL(string: "https://acme.api.k9o.dev")!
let gate = try GateClient(orgBaseURL: orgURL, projectSlug: "tasks-app")

let result = try await gate.signIn(email: "alice@example.com", password: "a-strong-password")

print("Signed in as \(result.user.email) (\(result.user.id))")
print("Access token expires at \(result.session.expiresAt)")
```

```text
Signed in as alice@example.com (eu_...)
Access token expires at 2026-01-01T12:00:00Z
```

`orgBaseURL` is the short address of your organization. On the first call the client asks it, without any credential, which regional host serves you, then sends every call there, so the email and password only ever go to your region. You can also pass the regional address (`https://acme.api-de01.k9o.dev`) and skip that step. `signIn` saves the refresh token in the Keychain for you.

Instead of the address you can pass your organization slug: `try GateClient(orgSlug: "acme", projectSlug: "tasks-app")` uses `https://acme.api.k9o.dev`. A full organization address or a custom domain is used as given, and `orgSlug` does not change it. With neither `orgBaseURL` nor `orgSlug`, construction throws `K9OGateConfigError.invalidBaseURL` (code `K9O_INVALID_BASE_URL`, context `["field": "baseUrl"]`). A malformed slug throws `K9OGateConfigError.invalidFieldValue` (code `K9O_INVALID_FIELD_VALUE`, context `["field": "orgSlug", "slug": <the value>]`). The error exposes `code`, `message` and `context`.

`signIn` first asks the project which region holds the email: one extra request that carries only the email. The SDK sends the password only to a region host of your own organization and apex, and otherwise to the base URL. Nothing from that step is cached, apart from a note of which region issued the session so that refresh and sign-out go to the same place. A `429` or `503` from that step is thrown as the usual `K9OGateError` (`.rateLimited` or `.regionUnavailable`) and is safe to retry. If the project's locate step answers 404, the client uses the base address.

#### Plain http and redirects

The client refuses a plain `http://` address to a host that is not loopback. Construction throws `K9OGateConfigError.insecureBaseURL` (code `K9O_INVALID_BASE_URL`, context `["host": <host and port>]`) before anything is sent, because the email, the password and every token would travel unencrypted. Loopback means `localhost`, `127.0.0.1`, `[::1]` and `*.localhost`, matched by name and never by what the name resolves to; `localhost.evil.com` is not loopback. A scheme other than `http` and `https` is refused too.

An install that serves only plain http, such as an air-gapped network, opts in explicitly: pass `allowInsecureHttp: true`, or set `K9O_ALLOW_INSECURE_HTTP` to `1` or `true` (no other value turns it on). `allowInsecureHttp: false` turns the environment opt-in off for that client. There is no domain allow-list, and the opt-in is never saved in the Keychain or anywhere else. Each host gets one warning per process: `warning: <host> is reached over plain http; credentials and tokens travel unencrypted. Set up TLS where you can.`

**Which redirects are followed**

- The client follows redirects itself: only 301, 302, 303, 307 and 308, at most 5 hops.
- A redirect from https to http is refused with or without the opt-in, and so is a `Location` that carries a user name or password.
- A redirect to another origin is refused before anything is sent there, and a same-origin redirect is followed within the same 5 hops with the bearer token kept.
- The one exception is the public storage read (`/@<project>/storage/public/<bucket>/<key>`), which answers with a redirect to a presigned object URL: that one hop is followed as a GET with no body and without the bearer token, cookies or any `x-k9o-*` header, and nothing after it is followed.

**Push devices**

- The home-region `308` of the push-device routes keeps its own rule (see [Push devices](#14-push-devices)).

**Refusals**

- A refusal throws `K9OGateError.redirectRefused` (code `K9O_REDIRECT_REFUSED`) naming the status and the origin of the target, never its path or query.

**Your own session or transport**

- A `urlSession` you pass never follows a redirect either: every request the client sends on it carries a per-task delegate that hands each redirect back to the client, and a task delegate's answer wins over the session's own delegate, so your session's redirect handling does not apply to these requests.
- A `probeTransport` or an OAuth `transport` closure is opaque to the client and must return a 3xx answer unfollowed: one that follows a redirect itself has already sent the request (for the OAuth token request, its form body) to the redirect target by the time the client refuses the answer.
- iOS App Transport Security also blocks plain http at the operating system.

See all [client options](#161-client-options).

#### Custom transport

A transport you supply MUST NOT follow redirects: it returns a 3xx answer as it is, and the SDK applies the redirect rules itself. A `urlSession` you pass cannot follow: each request carries a task delegate that hands the redirect back. A `probeTransport` or an OAuth `transport` closure is opaque: it MUST return a 3xx unfollowed and MUST report the final URL as the URL of the `HTTPURLResponse` it returns. A transport that follows anyway has already sent the request, with its credential and body, to the redirect target; a check made afterwards only withholds the answer.

[↑ Back to Contents](#contents)

## B. Sessions

### 6. Refresh and sign out

With no argument, `refreshToken()` uses the stored refresh token and returns a new access token, the next refresh token and the access token's expiry.
Each refresh replaces the refresh token: the one you sent stops working. The client saves the new one to the Keychain before `refreshToken()` returns, and it refreshes one at a time, so calls made together share one request and a token is never sent twice.

```swift
let refreshed = try await gate.refreshToken()

print("New access token expires at \(refreshed.expiresAt)")
```

```text
New access token expires at 2026-01-01T13:00:00Z
```

`signOut()` revokes the session and deletes the stored refresh token. It returns `true` when a live session was revoked.

```swift
let revoked = try await gate.signOut()

print("Revoked: \(revoked)")
```

```text
Revoked: true
```

See all [methods](#163-methods).

[↑ Back to Contents](#contents)

### 7. Session lifetime

Three settings control how long an end user's session lasts. A project administrator sets them for the project in the Console, under the project's Gate settings, Sessions. The values below are the defaults, and each has a range:

| Setting | Default | Range |
|---|---|---|
| Access token lifetime | 30 minutes | 5 to 60 minutes |
| Sign out after inactivity | 30 days | 1 hour to 90 days |
| Maximum session length | 90 days | 1 hour to 365 days |

Refresh is where the limits are checked. Inactivity counts from the last successful refresh, so it is measured to within one access-token lifetime. A refresh token never outlasts either limit. A changed setting applies to existing sessions at their next refresh, and a shorter maximum ends the sessions already past it.

**Refresh tokens**

- **A refresh token works once.** Each refresh answers a new refresh token and the old one stops working. Sending an old one again counts as a replay: the gateway ends the session, and `refreshToken()` throws `.sessionEnded(reason: .replay, requestId:)`. The new token then fails the same way, with `.revoked`. The client deletes the stored token on any of these, and the user must sign in again.
- **A session that has ended says why.** `sessionEndReason` on the error is `.inactive` (past the sign-out-after-inactivity limit), `.maxLength` (past the maximum session length), `.revoked` (signed out, ended by a password reset, or ended by `revokeAllSessions`) or `.replay` (see above). It is kept when `errors` is `.redacted`. A token the gateway does not know, or one for a locked user, throws `.invalidCredentials` and also deletes the stored token.
- **Keep your own refresh token only if you must.** If your app keeps a copy outside the Keychain, replace it with the `refreshToken` that each refresh returns, and never refresh from two places at once.

**Signing out**

- **`signOut` ends this device's session.** It revokes the session that the stored refresh token belongs to. The same user's sessions on other devices stay valid.
- **`revokeAllSessions(accessToken:)` ends every session of the user.** Pass the access token that `signIn` or `refreshToken` returned, not a refresh token.
  - It ends the user's sessions on every device, this one included, deletes the stored refresh token and returns how many sessions ended.
  - Each ended session's next refresh is refused with `K9O_SESSION_EXPIRED`; the error is `.sessionEnded(reason: .revoked, ...)`.
  - An operator's token is refused with `K9O_TRUST_ZONE_VIOLATION` (403), and a token issued for another project with `K9O_PROJECT_SCOPE_MISMATCH` (403).
  - The stored token is left as it was when the call fails.
  - Access tokens already issued keep working until they expire, so drop yours too.
- **An access token outlives sign-out.** One that was already issued keeps working until it expires, up to the access token lifetime you set, because it carries no session id and Gate keeps no list of revoked access tokens. The exception is a user who is no longer active: a locked or erased user's access tokens are refused at once.

**Session limits and resets**

- **A session that has passed a limit is refused.** The refresh answers 401 `K9O_SESSION_EXPIRED`, and `context.reason` is `inactive`, `max_length`, `revoked` (after sign-out) or `replay` (a used refresh token sent again). Send the user through sign-in again.
- **A password reset ends every existing session of that user.** The session the reset itself opens stays. Erasing a user locks them and revokes every session; an administrator's reset of a user's second factor also revokes every session.

[↑ Back to Contents](#contents)

### 8. Keychain storage

The refresh token is saved with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`.
It is not synced to iCloud or moved to a new device.

To manage tokens yourself, turn storage off with `tokenStore: nil`.
Then pass the refresh token to `refreshToken(refreshToken:)` and `signOut(refreshToken:)`.
The `signIn` result holds it in `result.session.refreshToken`.

```swift
let gate = try GateClient(orgBaseURL: orgURL, projectSlug: "tasks-app", tokenStore: nil)
```

[↑ Back to Contents](#contents)

### 9. Passkeys, authenticator apps, password reset and invitations

These calls are the wire layer for the end-user flows beyond password sign-in. The passkey calls carry WebAuthn options and credentials between your app and the gateway. They do not call the platform's passkey API (AuthenticationServices): hand the options `begin` returns to that API, and pass the credential it makes, in its JSON form, to `finish`.

Calls that act for a signed-in end user take that end user's access token as `bearerToken`. Calls that start a sign-in or redeem a token send no credential.

| Call | Needs | Returns |
|---|---|---|
| `passkeys.register.begin(bearerToken:)` | The end user's access token | `K9OPasskeyOptions` |
| `passkeys.register.finish(response:label:bearerToken:)` | The end user's access token and the credential from the authenticator | `K9OPasskeyRegistration` |
| `passkeys.signIn.begin(email:)` | Nothing; `email` is optional | `K9OPasskeyOptions` |
| `passkeys.signIn.finish(response:)` | The assertion from the authenticator | `K9OPasskeySignIn` with a `session` |
| `mfa.challenge(challengeId:code:resident:)` or `mfa.challenge(_:code:)` | The `challengeId` and `resident` of a sign-in's `mfa` answer, and the person's current authenticator code; no bearer token | `K9OMfaChallengeResult` with a `session` |
| `mfa.totp.enroll(label:bearerToken:)` | The end user's access token | `K9OTotpEnrollment` with the `secret` and an `otpauth://` `uri` |
| `mfa.totp.confirm(factorId:code:bearerToken:)` | The end user's access token and the code | `K9OTotpConfirmation` |
| `mfa.methods.list(bearerToken:)` | The end user's access token | `K9OMfaMethodList` (`methods`, each with `id`, `type`, `label`, `verifiedAt`, `createdAt`) |
| `mfa.methods.rename(methodId:label:bearerToken:)` | The end user's access token and the new name | `K9OMfaMethod` |
| `mfa.methods.delete(methodId:bearerToken:)` | The end user's access token | `K9OMfaMethodDeletion` (`deleted`) |
| `passwordReset.request(email:)` | Nothing | `K9OPasswordResetRequest` |
| `passwordReset.redeem(token:newPassword:)` | The token from the email | `K9OPasswordResetRedemption` |
| `invitations.redeem(token:password:displayName:)` | The token from the invitation | `K9OInvitationRedemption` |
| `verifySession(token:bearerToken:)` | A credential for your backend, and the end user's access token to check | `K9OSessionVerification` |

```swift
let options = try await gate.passkeys.signIn.begin(email: "user@example.test")
// Give options.json to the platform's passkey API, which returns an assertion; convert it to its JSON form.
let assertion: [String: K9OJSON] = try await makeAssertion(from: options.json) // your code
let result = try await gate.passkeys.signIn.finish(response: assertion)
```

**Passkeys**

- A passkey challenge is single-use and short-lived. A challenge that is invalid, expired or used, or a credential that does not verify, throws `K9OGateError.unknown` with `statusCode` 400 and `code` `K9O_INVALID_FIELD_VALUE`.

**Second factors**

- `mfa.challenge` finishes a sign-in that answered `mfa`, from any door.
  - The code goes to `resident.origin`, and only after the SDK has checked that origin: `https` with no port, path, query or user info, and a regional gateway host of the same organization with the region code in `resident.region`.
  - Any other origin throws `K9OGateError.invalidField` (field `resident`, reason `origin_refused`) before anything is sent, and so does a `challengeId` outside 16 to 128 characters or a `code` outside 4 to 10.
  - A wrong code, or a challenge that is expired, used or out of its 5 tries, throws `K9OGateError.invalidCredentials`; repeated wrong codes throw `K9OGateError.rateLimited` for 15 minutes.
  - No error carries the code or the challenge id.
- `mfa.totp.enroll` shows the `secret` and the `uri` once.
  - The authenticator does nothing until `confirm` succeeds.
  - Adding a second or later authenticator needs a recent step-up on the session, and the person's first needs a sign-in within the last 300 seconds; without that the call throws with code `K9O_STEP_UP_REQUIRED` (401), and over the cap of 2 authenticator apps `K9O_STATE_CONFLICT` (409).
  - When this is the person's first confirmed authenticator, their other sessions end and the answer carries a new `session`.
  - A wrong or expired code throws `K9OGateError.invalidCredentials`.
- `mfa.methods.list` returns authenticator apps (`totp`, confirmed or not) and passkeys (`webauthn`), oldest first. `mfa.methods.delete` sends no request body (the route declares none), so a code cannot be sent with it. When the gateway wants a recent step-up first, the call throws `K9OGateError.unknown` with `code` `K9O_STEP_UP_REQUIRED` or `K9O_MFA_REQUIRED`. `deleted` is `false` when the end user has no such method.
- A label is trimmed, 1 to 64 characters (at most 256 UTF-8 bytes), has no control or bidirectional-override characters, and is unique among the user's factors. These rules apply to `mfa.methods.rename`, to the `label` of `mfa.totp.enroll` (default `Authenticator app`) and to that of `passkeys.register.finish` (default `Passkey`). `rename` throws `K9OGateError.unknown` with `code` `K9O_STATE_CONFLICT` (409, reason `label_taken`), `K9O_INVALID_FIELD_VALUE` (400) or `K9O_NOT_FOUND` (404), and `K9OGateError.rateLimited` (429) over 10 renames, refilling one per minute.

**Password reset and session checks**

- `passwordReset.request` answers the same whether or not the address has an account, and asks the project which region holds the email first, like `signIn`. The token works once and expires after one hour. A deployment with no mail relay answers 503 `K9O_EMAIL_NOT_CONFIGURED`. `passwordReset.redeem` returns a `session`, or an `mfa` challenge and no session when the account has a confirmed authenticator.
- A token that `verifySession` refuses (invalid, expired, for another project, or for an end user who is no longer active) is an answer with `valid` `false` and a `reason`, not an error.
- None of these calls stores a refresh token. Keep the `session` they return the way you keep one from `signIn`.

[↑ Back to Contents](#contents)

### 10. Sign-up and one-time codes

No bearer token is sent on these calls.

```swift
// 1. Create the account. The answer is the user and never a session, whether or not the address was already held.
let created = try await gate.signUp(email: "ada@example.test", password: password, displayName: "Ada")

// 2. The person types the six-digit code from the email; send it with the password the sign-up chose.
_ = try await gate.email.verify(email: "ada@example.test", code: code, password: password)

// 3. Sign in. Or skip the password: ask for a one-time code and verify it.
_ = try await gate.passwordless.requestOtp(email: "ada@example.test")
let result = try await gate.passwordless.verifyOtp(email: "ada@example.test", code: codeFromEmail)
if let mfa = result.mfa {
    _ = try await gate.mfa.challenge(mfa, code: authenticatorCode) // finishes the sign-in
}
print("Output: \(result.verified)")
```

```text
Output: true
```

- `signUp(email:password:displayName:)` answers the same for a new address and a held one; the SDK adds nothing that tells them apart. The person confirms the address with `email.verify`, then signs in. Nothing is checked before `signUp` is sent: the password policy, the address and the display name are the gateway's to refuse (`K9OGateError.unknown` with `statusCode` 400 and `code` `K9O_INVALID_FIELD_VALUE`). It stores nothing.
- `email.verify(email:code:password:)` checks before it sends, in this order: `email` (3 to 254 UTF-16 code units with an `@`, reason `email_invalid`), `code` (six ASCII digits, `code_format`) and `password` (1 to 1,024 UTF-16 code units, `password_length`). A refusal is `K9OGateError.invalidField` (code `K9O_INVALID_FIELD_VALUE`) with that `field` and `reason`, thrown before any request. A wrong code or password, an expired or used code, or no sign-up waiting for the address throws `K9OGateError.invalidCredentials`, and too many wrong tries `K9OGateError.rateLimited`.
- `passwordless.requestOtp(email:purpose:)` and `passwordless.verifyOtp(email:code:purpose:)` ask the project which region holds the email first, like `signIn`.
  - `purpose` (`K9OOtpPurpose`) is left out when `nil` and the gateway defaults it to `signin`, the only purpose whose `verifyOtp` signs the person in; send the same `purpose` to both.
  - For `signin`, `verifyOtp` stores the session's refresh token, or, when the account has a confirmed authenticator, answers an `mfa` challenge and no session and stores nothing: finish it with `mfa.challenge(_:code:)`.
  - `methodsRemoved` `true` means the person's set-up sign-in methods were removed with this first proof: show them a notice.
- No error these calls throw carries the password or the code, whatever the server or the network layer sent back. The SDK never logs or stores a code or a password.

#### Magic link in the app

**The link**

- The emailed link opens your app and signs the person in.
- It works only on the device that asked for it: `requestNativeMagicLink` makes a secret verifier from the system random source (32 bytes, base64url, fresh for every request), keeps it in a store you pass, and sends only its SHA-256 challenge (`S256`; there is no `plain`).

**The store**

- The store holds one `NativeMagicLinkEntry` (`verifier` and `origin`, the origin the request actually went to: the located region, or the configured base) as a single item.
- Pass the same store to both calls.
- `KeychainNativeMagicLinkStore()` keeps the entry as one Keychain item with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, so it never leaves the device; `MemoryNativeMagicLinkStore` is for tests only.
- A store of your own implements `put(_:)`, `get()` and `remove()` over the same entry.

**Credentials**

- No bearer token is sent.

```swift
let store = KeychainNativeMagicLinkStore()

// 1. Ask for a link. `redirectUri` is one of the app's registered redirects (its universal link or its custom scheme).
_ = try await gate.passwordless.requestNativeMagicLink(
    email: "ada@example.test", clientId: "k9o_cli_EXAMPLE", redirectUri: "com.example.portal:/auth/callback", store: store)

// 2. The OS opens the app with the emailed URL: <redirectUri>#t=<token>. Pass it unchanged.
switch try await gate.passwordless.completeNativeMagicLink(url: openedURL.absoluteString, clientId: "k9o_cli_EXAMPLE", store: store) {
case .signedIn(let result):
    if let mfa = result.mfa { _ = try await gate.mfa.challenge(mfa, code: authenticatorCode) } // finishes the sign-in
case .malformedLink(let text), .verifierMissing(let text):
    show(text) // a fixed sentence for the person
}
```

- `requestNativeMagicLink(email:clientId:redirectUri:store:)` checks `email` (3 to 254 UTF-16 code units with an `@`, reason `email_invalid`), `clientId` (1 to 255, `client_id_invalid`) and `redirectUri` (1 to 2,048, `redirect_uri_invalid`) first; a refusal is `K9OGateError.invalidField` and nothing is sent or stored.
  - It then asks the project which region holds the email, puts the new verifier in the store and sends the challenge.
  - If the send fails for any reason, the verifier is deleted again.
  - A new request replaces the entry, so only the newest link opens on this device.
  - The answer is `K9ORequestMagicLinkResult` (`magicLink.sent`, `magicLink.expiresAt`, and `debugLink` on a test deployment only; it prints as `<redacted>`).
  - A redirect the project does not allow throws `K9OGateError.unknown` with code `K9O_GATE_REDIRECT_NOT_ALLOWED`, and too many links for an address `K9OGateError.rateLimited`.
- `completeNativeMagicLink(url:clientId:store:)` reads the token from the URL fragment (`t`) and nowhere else; a `t` in the query or the path is never read. `parseNativeMagicLinkUrl(_:)` does only that step, with no store and no network: the fragment is what follows the first `#`, split on `&`; exactly one part named `t` must exist, with 1 to 512 characters of `A-Z a-z 0-9 - _` and no percent-decoding.
- Two cases return a value and make no gateway call: `.malformedLink` (no usable token; the store is untouched) and `.verifierMissing` (the store holds no usable entry, because the link was requested on another device or the app was reinstalled; the person is told to request a new link on this device).
  - Otherwise the token and the verifier are sent once, never retried, to the origin stored with the verifier (the origin the request went to), with no locate step.
  - That origin is never read from the link: a host, origin or redirect named in the URL changes nothing.
  - The stored origin is checked first: it must be the configured base itself, or a regional gateway host of the same organization in its canonical form (`https`, lowercase host, no port, path, trailing slash, query or user info); any other entry counts as no verifier, is deleted, and answers `.verifierMissing` with no request.
- The verifier is deleted when the gateway answers and when it refuses with a 4xx other than 429 (the link is spent or this verifier cannot open it: `K9OGateError.invalidCredentials` for 401). It is kept when no answer came (lost connection, 5xx, 429), so the person can open the link again. A wrong verifier counts as a try, and five tries end the link.
- A `session` answer is stored like `signIn`'s, and the origin the redeem went to is remembered as its refresh origin; an `mfa` answer has no session and stores nothing. `methodsRemoved` `true` means the person's set-up sign-in methods were removed with this first proof: show them a notice.
- No error, `description` or `dump` carries the token, the verifier, the challenge or the opened URL, and the SDK never logs them.

[↑ Back to Contents](#contents)

### 11. Sign in through the Gate host (OAuth)


An app can send the end user to the project's own sign-in page on its Gate host, instead of drawing a password or passkey form itself. This is OAuth 2.0 authorization code with PKCE for a public client: there is no client secret, no `scope` and no ID token. `K9OOAuthClient` runs the whole flow. It opens no browser and keeps no storage of its own: you pass both.

```swift
import K9OGate

let auth = try K9OOAuthClient(
    gateOrigin: URL(string: "https://k3v7q2mxa4b6c8de.gate-de01.k9o.dev")!,
    apiBaseURL: URL(string: "https://acme.api-de01.k9o.dev")!,
    projectSlug: "member-portal",
    projectId: "prj_01j9x2k4m7",
    clientId: "app_7Hq2Lk9Xw4Rt",
    redirectURI: "com.example.portal:/oauth/callback",
    store: KeychainTokenStore.forOAuth(),
    browser: K9OOAuthBrowsers.webAuthenticationSession(presentationAnchor: { signInWindow })
)

let session = try await auth.signIn()
print("Output: \(session.sub) \(session.groups.joined(separator: ","))")

let accessToken = try await auth.getAccessToken()
try await auth.signOut()
```

```text
Output: eu_01j9x2k4m7 staff
```

- `gateOrigin` is the project's Gate origin, shown in the Console on the project's Gate integration page. An end-user app takes it as configuration.
- `clientId` and `redirectURI` come from the project's end-user apps. `redirectURI` must be one of the app's registered redirects, exactly. An iOS app registers a `native` app with a private-use scheme such as `com.example.portal:/oauth/callback`, and lists the scheme in its URL types.
- `browser` is `(authorizeURL, redirectURI) async throws -> URL?`: it opens the URL and returns the full URL the browser came back to, or `nil` when the user closed it (a thrown error is reported as `K9OOAuthError.cancelled`). `K9OOAuthBrowsers.webAuthenticationSession(presentationAnchor:ephemeral:)` is one built on `ASWebAuthenticationSession`; the callback scheme is the scheme of `redirectURI`, and `ephemeral: true` asks for a private session that shares no cookies with Safari. Pass your own closure to use another way of opening the page.
- `store` is a `K9OOAuthTokenStore`: three async calls (`get`, `set`, `delete`) that keep one opaque string. There is no default. `KeychainTokenStore.forOAuth()` keeps it in the Keychain under its own account, apart from the refresh token `GateClient` keeps. Use one client per store: each refresh replaces the refresh token. `K9OOAuthInMemoryTokenStoreForTestsOnly` exists for tests only.
- Without a cryptographically strong random source (`SecRandomCopyBytes`), sign-in does not start and no browser opens.

What the client checks:

- The callback must be on `redirectURI` exactly, carry each parameter once, carry `iss` equal to the Gate origin (RFC 9207), and carry the `state` this sign-in made. Response parameters in the fragment are refused. Any failure throws `K9OOAuthError.callbackRefused(_:)`, and nothing is sent.
- An `error` callback, once its `iss` and `state` pass, throws `K9OOAuthError.authorizationFailed(_:)` with the RFC 6749 code (`.accessDenied`, `.invalidRequest`, ...), or `.unknown`. A closed browser throws `.cancelled`.
- **A cancel right after the browser opens usually means the app is not set up.** If the sign-in page never shows and the browser comes straight back as `.cancelled` (reason `cancelled`), check that the client id is the app's `app_...` id and that the redirect URI is registered for that app exactly as you pass it.
  - The Gate host answers an unknown app or an unregistered redirect with a static error page and no redirect, so the SDK sees only a closed browser.
  - Pass `browserTimeout` (seconds, `nil` by default) to stop waiting for a browser that never answers: `authorize` then throws `K9OOAuthError.browserTimedOut` (code `K9O_OAUTH_CANCELLED`, reason `timeout`), and a late answer is ignored.
- Every access token is verified before it is handed out: its signature against `GET <apiBaseURL>/@<projectSlug>/auth/jwks` (`EdDSA`, `ES256` or `RS256`; `none` and every other algorithm are refused), `aud` against `projectId`, `exp`, and `app_id` against `clientId`.
  - A token whose `kid` is not in the key set is refused.
  - `iss` is checked against the region API issuer, `https://api-<region>.<apex>` (derived from `apiBaseURL` and the region in `gateOrigin`; pass `tokenIssuer` when your hosts have another shape).
  - It is never compared with the Gate origin: the discovery `issuer` and the callback `iss` are the Gate origin, and access tokens carry the API issuer.
- A token that fails a check other than expiry ends the session: the store is cleared, the refresh token is revoked, and `K9OOAuthError.signInAgain(reason: .tokenRejected, failure:)` is thrown.
- No redirect is followed from the token or revoke endpoint, and `scope` is never sent. The Gate origin must be `https`. A `urlSession` you pass is held to this too (a per-task delegate hands every redirect back); a `transport` closure must return a 3xx unfollowed, because one that follows has already sent the request to the target when the client refuses its answer.

Sessions and refresh:

**Session and token**

- `getSession()` returns a `K9OOAuthSession` (`accessToken`, `expiresAt`, `sub`, `sid`, `appId`, `groups`, `roles`, `authTime`, `amr`), or `nil` when signed out. `groups` and `amr` are empty when the token carries none. `getAccessToken()` returns the token alone. Both refresh first when the token expires within `refreshSkewSeconds` (60). A session prints its access token as `<redacted>`.

**Refresh**

- A refresh is single-flight: callers that need a token while a refresh is running wait for that one request, and all of them get its result or its error.
- Each refresh replaces the refresh token, and the new one is saved before the call returns. A used refresh token sent again ends the session at the Gate host.

**Failures**

- `.signInAgain` is terminal: the store is already cleared. `reason` is `.notSignedIn`, `.invalidGrant` (the code or refresh token was refused: expired, revoked, ended, or a replay), `.tokenRejected`, or `.signedOut` (`signOut()` ran while the request was in flight).
- A 429 is waited out once, for up to `maxRetryAfterSeconds` (60), and sent again with the same refresh token: the Gate host answers 429 before it reads the token. A longer wait throws `.rateLimited(retryAfterSeconds:)`.
- A 5xx, a timeout, a lost connection or an unreadable 200 throws `.refreshUncertain(reason:statusCode:)`, and the client does not retry. The request may have reached the Gate host and rotated the token, and the stored token is the old one; sending it again would then be a replay, which ends the session. Call `refresh()` again when the app chooses to, for example when the network is back; when the first request did rotate the token, that call throws `.signInAgain`.

**Signing out**

- `signOut()` clears the store first, then revokes the refresh token at the Gate host. Revocation is best effort: `revoked` `false` means the Gate host did not confirm it. Access tokens already issued stay valid until they expire. A refresh in flight when `signOut()` runs revokes its new token instead of saving it.

`K9OOAuthClient.fetchAuthorizationServerMetadata(gateOrigin:)` reads `<gateOrigin>/.well-known/oauth-authorization-server` and refuses metadata whose `issuer` is not the Gate origin, whose endpoints are not on that origin over https, or that lacks `code`, S256 or the `iss` callback parameter. The client itself uses the Gate host's fixed paths and does not need it.

Every `K9OOAuthError` carries fixed words only: no code, verifier, state, token or callback query appears in an error, its `description`, or a `dump`.

| Code | Case |
|---|---|
| `K9O_OAUTH_CALLBACK_REFUSED` | `.callbackRefused(_:)`: the callback failed a check |
| `K9O_OAUTH_AUTHORIZATION_ERROR` | `.authorizationFailed(_:)`: the Gate host refused the sign-in |
| `K9O_OAUTH_CANCELLED` | `.cancelled`: the user closed the browser; `.browserTimedOut`: `browserTimeout` passed (reason `timeout`) |
| `K9O_OAUTH_SIGN_IN_AGAIN` | `.signInAgain(reason:failure:)`: the session is over and the store is cleared |
| `K9O_OAUTH_REFRESH_UNCERTAIN` | `.refreshUncertain(reason:statusCode:)`: a refresh got no usable answer; not retried |
| `RATE_LIMITED` | `.rateLimited(retryAfterSeconds:)` |
| `K9O_OAUTH_PROTOCOL_ERROR` | `.protocolFailure(reason:statusCode:field:)`: any other failed token, revoke or key-set request |
| `K9O_OAUTH_STORE_FAILED` | `.tokenStoreFailed(operation:)`: your store threw |
| `K9O_OAUTH_RANDOM_UNAVAILABLE` | `.randomUnavailable`: no cryptographically strong random source |
| `K9O_INVALID_BASE_URL`, `K9O_INVALID_FIELD_VALUE` | `.invalidConfiguration(field:reason:)`: an option was refused before anything was sent |

[↑ Back to Contents](#contents)

## C. Use the token

### 12. Read token claims

`K9OAccessToken.decode` reads an access token on the device. It does not verify the signature, so do not use it for security decisions.

Custom claims are flat keys of the form `ext.<namespace>.<name>`. `customClaim(namespace:name:)` reads one of them.

```swift
if let token = K9OAccessToken.decode(result.session.accessToken) {
    let role = token.customClaim(namespace: "partners", name: "partner_role") as? String
    print("Partner role: \(role ?? "none")")
}
```

```text
Partner role: extension_org_admin
```

`customClaims` returns every `ext.` claim, keyed by its full name, for example `ext.partners.partner_role`.

[↑ Back to Contents](#contents)

### 13. K9OCore

The second library, `K9OCore`, is a project-plane client with two calls: `ai.embed` and `ai.generate`.

```swift
import K9OCore

let core = try K9OCoreClient(baseURL: orgURL, projectSlug: "tasks-app", accessToken: accessToken)
let response = try await core.ai.embed(input: .one("Write the README"))
let vectors = response.data.embeddings
```

The platform rejects an end user's token for this call. Use the token of a project member or an extension.

See [related packages](#165-related-packages).

[↑ Back to Contents](#contents)

### 14. Push devices

A signed-in end user registers the device's push token so the project can send to it. Every call takes the end user's access token as `bearerToken`. A project member's token is refused with `K9O_TRUST_ZONE_VIOLATION`.

```swift
let registered = try await gate.devices.register(
    K9ORegisterDeviceInput(
        app: "storefront-ios",
        platform: .ios,
        service: .apns,
        token: apnsTokenFromTheOs,
        environment: .production
    ),
    bearerToken: accessToken
)
print("Output: \(registered.deviceId) \(registered.service.rawValue)")

// The OS gave the app a new token.
_ = try await gate.devices.refresh(deviceId: registered.deviceId, token: newTokenFromTheOs, bearerToken: accessToken)

let mine = try await gate.devices.list(bearerToken: accessToken)
print("Output: \(mine.count) device")

// At sign-out.
_ = try await gate.devices.remove(deviceId: registered.deviceId, bearerToken: accessToken)
```

```text
Output: dvc_7Hq2Lk9Xw4Rt apns
Output: 1 device
```

**Registering and records**

- `register(_:bearerToken:)` answers the existing record when the same token is already registered for that app, platform and service. A token held by another end user moves to the caller.
- `app` is a lowercase slug you choose: `^[a-z][a-z0-9-]{0,62}$`. `platform` is `.ios` or `.android`. `service` is `.apns` (iOS only: even-length hex, 64 to 200 characters, with `environment` `.sandbox` or `.production`) or `.fcm` (100 to 4,096 characters of letters, digits, `_`, `:` and `-`, with no `environment`). An android device takes `.fcm` only.
- The client checks these before it sends. A value that fails throws `K9OGateError.invalidField(field:reason:)` (code `K9O_INVALID_FIELD_VALUE`, no status): `reason` is `service_unknown`, `token_format`, `app_invalid`, `platform_unknown`, `service_platform_mismatch`, `environment_required` or `environment_not_fcm`. A device id that is empty, over 68 characters, `.` or `..` (also as `%2e`) is refused with `reason` `required`, `too_long` or `dot_segment`. The error never carries the token.
- A device record is `K9ODevice`: `deviceId`, `app`, `platform`, `service`, `environment`, `registeredAt` and `lastRefreshedAt`. The token is never returned. `refresh` takes a token in either service's format.

**Errors**

- The gateway answers 422 `K9O_MESSAGING_PUSH_PAYLOAD_INVALID`, 410 `K9O_USER_FIELD_DEK_SUBJECT_ERASED` (the end user was erased), 503 `K9O_KEY_SERVICE_UNAVAILABLE` (retry shortly) and 404 `K9O_MESSAGING_DEVICE_NOT_FOUND` (an unknown device, or another end user's) as `K9OGateError.unknown` with the status and `code`, and 429 `K9O_RATE_LIMITED` (`push_device_calls`: 30 registrations and refreshes an hour for each end user) as `K9OGateError.rateLimited`.
- No error these calls throw carries the push token or the bearer token, in its description, `code`, `recommendation`, body or any text a server or the network layer sent back. `K9ORegisterDeviceInput` shows its token as `<redacted>` in `print`, `String(describing:)` and `dump`.

**Limits and home region**

- A project keeps at most 10 devices for one app and end user; the 11th replaces the oldest. A device not refreshed in 90 days is removed, so refresh on each launch.
- These routes answer only at the project's home region. From another region the gateway answers `308` with the home host. The client follows it once, to your organization's regional gateway host over https, for the same path, and sends the token there. Any other redirect from these routes is refused with `K9OGateError.redirectRefused`. Every other call keeps the redirect policy described under [Plain http and redirects](#plain-http-and-redirects).

[↑ Back to Contents](#contents)

## D. Troubleshoot

### 15. Handle errors

Every call throws `K9OGateError`. Catch the cases you care about.

```swift
do {
    _ = try await gate.signIn(email: "alice@example.com", password: "wrong-password")
} catch K9OGateError.invalidCredentials {
    print("Wrong email or password.")
} catch K9OGateError.network(let error) {
    print("Network problem: \(error.localizedDescription)")
} catch {
    print("Sign-in failed: \(error.localizedDescription)")
}
```

```text
Wrong email or password.
```

See all [error cases](#162-error-fields).

[↑ Back to Contents](#contents)

## E. Reference

### 16. Appendix

- [Client options](#161-client-options)
- [Error fields](#162-error-fields)
- [Methods](#163-methods)
- [Types](#164-types)
- [Related packages](#165-related-packages)
- [About Kilimanjaro](#166-about-kilimanjaro)

#### 16.1 Client options

`try GateClient(orgBaseURL:projectSlug:tokenStore:urlSession:allowInsecureHttp:probeTransport:)`, or `try GateClient(orgBaseURL:orgSlug:projectSlug:tokenStore:urlSession:allowInsecureHttp:probeTransport:)` when you pass `orgSlug`

| Option | Meaning |
|---|---|
| `orgBaseURL` | Optional when `orgSlug` is given. Your organization's API address, short (`https://acme.api.k9o.dev`) or regional (`https://acme.api-de01.k9o.dev`). The short address is resolved once to your region with a request that carries no credentials; every call then goes to the regional host. A regional address is used as given |
| `orgSlug` | Your organization's slug, e.g. `acme`. `orgBaseURL` is optional when you give it, and the client uses `https://acme.api.k9o.dev`. It is only used to build the address: a full organization address or a custom domain is used as given |
| `projectSlug` | The project's slug |
| `tokenStore` | A `KeychainTokenStore`; default is Keychain storage, `nil` turns storage off |
| `urlSession` | The `URLSession` to use; default is an ephemeral session that reports redirects instead of following them |
| `allowInsecureHttp` | `true` allows a plain `http://` address to a host that is not loopback; `false` refuses it even when `K9O_ALLOW_INSECURE_HTTP` is set; `nil` (default) follows the environment |
| `probeTransport` | A custom way to send the credential-free region request; default is a session with the configuration of `urlSession` that does not follow redirects |
| `errors` | `.full` (default) keeps the gateway's code, recommendation and body on an error. `.redacted` drops them for an unknown code, and gateway text otherwise; see [Error fields](#162-error-fields) |

`KeychainTokenStore(service:account:)` lets you choose the Keychain service and account names.

#### 16.2 Error fields

An app shows `publicMessage` to its users: a fixed sentence chosen by status class, which never contains the gateway's text. `code`, `recommendation`, `statusCode` and `retryAfterSec` are for logs and for your own handling, and `errorDescription` is for logs too. A `K9O_*` code this SDK does not name is kept in `code`, so a configuration fault is not read as a transient one. Set `errors: .redacted` on `GateClient` to drop an unknown code, its body and its recommendation; the status, `publicMessage` and any retry wait stay.

| Accessor | Meaning |
|---|---|
| `publicMessage` | The sentence an app shows its users. Same wording in every Gate client |
| `code` | The gateway code with its `K9O_` prefix, e.g. `K9O_MAGIC_LINK_REDIRECT_NOT_CONFIGURED`. Nil for a transport or decoding failure |
| `recommendation` | The gateway's next step as text, for logs |
| `statusCode` | The HTTP status, or nil for a transport or decoding failure |
| `retryAfterSec` | Seconds the gateway asks you to wait, when it sent one |
| `requestId` | The request id, from the `x-k9o-request-id` response header, for support and logs. Nil when the response has no such header, and for a transport or decoding failure. Kept in redacted mode |
| `errors` option | `.full` (default) or `.redacted`, set on `GateClient(...)` |

The typed cases and `.unknown` carry the same `requestId` as their associated value, read from the `x-k9o-request-id` header.

| Case | Meaning |
|---|---|
| `.invalidCredentials(requestId:)` | The email or password did not match |
| `.rateLimited(statusCode:body:requestId:)` | Too many sign-in attempts; safe to retry |
| `.regionUnavailable(statusCode:body:requestId:)` | The region that holds the email is unavailable; safe to retry |
| `.unauthenticated(requestId:)` | The session is missing, expired or revoked, or no refresh token is stored |
| `.sessionEnded(reason:requestId:)` | The gateway ended the session, and `reason` (`.inactive`, `.maxLength`, `.revoked` or `.replay`) says why; the user must sign in again |
| `.forbidden(requestId:)` | The session may not perform this operation |
| `.network(Error)` | The request failed in transit |
| `.decoding(Error)` | The response was not in the expected shape |
| `.unknown(statusCode:body:requestId:)` | Any other non-2xx response, with the status, raw body and request id |
| `.redirectRefused(status:locationOrigin:reason:)` | A redirect the client will not follow (code `K9O_REDIRECT_REFUSED`) |
| `.invalidField(field:reason:)` | A value refused before anything was sent (code `K9O_INVALID_FIELD_VALUE`) |

#### 16.3 Methods

| Method | Meaning |
|---|---|
| `signUp(email:password:displayName:)` | Create an end user; returns `K9OSignUpResult` (the `user`, never a session); see [9a](#9a-sign-up-and-one-time-codes) |
| `email.verify(email:code:password:)` | Confirm a sign-up's address with the emailed six-digit code; returns `K9OVerifyEmailResult` |
| `passwordless.requestOtp(email:purpose:)`, `passwordless.verifyOtp(email:code:purpose:)` | Sign in with an emailed one-time code; `verifyOtp` returns a `session` (stored) or an `mfa` challenge |
| `passwordless.requestNativeMagicLink(email:clientId:redirectUri:store:)`, `passwordless.completeNativeMagicLink(url:clientId:store:)`, `passwordless.parseNativeMagicLinkUrl(_:)` | Sign in with an emailed link that opens only on the device that asked for it; see [Magic link in the app](#magic-link-in-the-app) |
| `signIn(email:password:)` | Sign in; returns `K9OAuthResult` |
| `refreshToken(refreshToken:)` | Get a new access token; returns `K9ORefreshResult` |
| `signOut(refreshToken:)` | End the session; returns `true` when a live session was revoked |
| `revokeAllSessions(accessToken:)` | End every session of the user, on every device, and delete the stored token; returns how many ended |
| `K9OAccessToken.decode(_:)` | Read a token's claims on the device |
| `customClaim(namespace:name:)` | One `ext.<namespace>.<name>` claim, or `nil` |
| `passkeys.register.begin`, `passkeys.register.finish`, `passkeys.signIn.begin`, `passkeys.signIn.finish` | Passkey registration and sign-in (wire layer) |
| `mfa.challenge` | Finish a sign-in that needs an authenticator code |
| `mfa.totp.enroll`, `mfa.totp.confirm` | Set up an authenticator app |
| `mfa.methods.list`, `mfa.methods.rename`, `mfa.methods.delete` | List, rename and remove the end user's second factors |
| `passwordReset.request`, `passwordReset.redeem` | Reset a password by email |
| `invitations.redeem` | Accept an invitation |
| `verifySession(token:bearerToken:)` | Check an end user's access token from your backend |
| `devices.register`, `devices.refresh`, `devices.remove`, `devices.list` | The end user's own push devices |
| `K9OOAuthClient.signIn`, `getSession`, `getAccessToken`, `refresh`, `signOut` | Sign in through the Gate host (OAuth); see [Sign in through the Gate host (OAuth)](#11-sign-in-through-the-gate-host-oauth) |

#### 16.4 Types

| Type | Fields |
|---|---|
| `K9OAuthResult` | `user`, `session` |
| `K9OEndUser` | `id`, `email`, `status`, `createdAt`, `updatedAt`, `lastSigninAt`, `roles`, `groups` |
| `K9OSession` | `accessToken`, `refreshToken`, `expiresAt` |
| `K9ORefreshResult` | `accessToken`, `refreshToken`, `expiresAt` |
| `K9OJSON` | A JSON value: `null`, `bool`, `number`, `string`, `array`, `object` |
| `K9OPasskeyOptions` | `challenge`, `json` |
| `K9OPasskeyRegistration` | `passkey` (`id`, `credentialId`) |
| `K9OPasskeySignIn` | `session` |
| `K9OTotpEnrollment` | `factor` (`id`, `secret`, `uri`) |
| `K9OTotpConfirmation` | `factor` (`id`, `verifiedAt`), `session` |
| `K9OPasswordResetRequest` | `reset` (`requested`, `expiresAt`), `debugToken` |
| `K9OPasswordResetRedemption` | `redeemed`, `endUserId`, `session`, `mfa` |
| `K9OMfaChallenge` | `required`, `challengeId`, `expiresAt`, `methodsAvailable`, `resident` |
| `K9OMfaChallengeResult` | `session` |
| `K9OInvitationRedemption` | `redeemed`, `user` (`id`, `email`), `session` |
| `K9OSessionVerification` | `valid`, `claims`, `reason` |
| `K9ORegisterDeviceInput` | `app`, `platform`, `service`, `token`, `environment` |
| `K9ODevice` | `deviceId`, `app`, `platform`, `service`, `environment`, `registeredAt`, `lastRefreshedAt` |
| `K9ORemovedDevice` | `deviceId`, `deleted` |
| `K9OPushPlatform`, `K9OPushService`, `K9OPushEnvironment` | Open values: `.ios`, `.android`; `.apns`, `.fcm`; `.sandbox`, `.production` |
| `K9OOAuthSession` | `accessToken`, `expiresAt`, `sub`, `sid`, `appId`, `groups`, `roles`, `authTime`, `amr` |
| `K9OOAuthError`, `K9OOAuthBrowser`, `K9OOAuthTokenStore` | The OAuth client's errors, browser closure and session store |
| `K9OAccessToken` | `subject`, `issuer`, `expiresAt`, `issuedAt`, `allClaims`, `customClaims` (flat `ext.` keys) |

#### 16.5 Related packages

| Library | What it does |
|---|---|
| `K9OGate` | Sign-in, refresh and sign-out (this page) |
| `K9OCore` | Project-plane client with `ai.embed` and `ai.generate`, in the same Swift package |
| `K9OVault` | A project's secrets, for project members, in the same Swift package |

#### 16.6 About Kilimanjaro

Kilimanjaro is a developer platform with a built-in governance runtime for building and operating critical applications — the ones that carry real data, real money, and real consequences. It implements the [Sovereign Application Platform architecture](https://docs.kilimanjaro.dev/architecture/sovereign-application-platform).

Developers and AI coding agents use its APIs, SDKs, and `k9o` CLI to manage application data and identity, deploy and invoke functions and AI agents, and publish and consume real-time streams. One policy language, expressed in JSON or YAML, governs platform operations; every consequential call is identified, evaluated, and recorded in a tamper-evident audit trail.

**Core Platform Components**

- **Keep (AI Security & Governance):** Guardrails, policy enforcement, and runtime controls for AI agents.
- **Pulse (Data Intelligence & Stream Processing):** Real-time event streams, live SSE feeds, and streaming analytics.
- **Gate (Identity & Data Scoping):** Authentication, session management, and automatic user- and tenant-scoped data access.
- **Kibo (Cryptographic Keys & Secrets Management):** Secrets vault and client-side encryption, with BYOK and HYOK support for externally managed cryptographic keys.
- **Governed Database (Operational Data Engine):** Policy-governed PostgreSQL access to application data, with region-pinned data residency and cross-border access controls.

[↑ Back to Contents](#contents)

### 17. License

Apache-2.0 © Formelo Inc. See `LICENSE` and `NOTICE`.

[↑ Back to Contents](#contents)
