# Security

Optional [trusted issuer login](docs/TRUSTED_LOGIN.md) deliberately grants a
server-authorized identity to a new device outside the ordinary transfer
flow. Its enrollment/issuance methods must never be exposed anonymously: the
embedding service owns issuer authorization and subject consent. Codes use a
separate HMAC domain, are one-use, expire after five minutes and atomically create
ordinary revocable bindings. Retain the candidate proof before redemption; exact
retries cannot revive revoked/deleted credentials. Ordinary owner-confirmed device
transfer has its own policy and verifier domain.

Applications requiring extra authorization for trusted login must configure the
same `login_authorizer` on every redeeming Store. It executes inside the locked
account/grant transaction before activation; denied checks create no binding.
Use its connection for replay counters so activation and factor consumption are
atomic. The independent per-account budget survives rollback. This hook does not
add a factor to other binding/transfer paths or existing-session authentication;
the embedding application must prevent alternate-route bypass. See the trusted
login contract for proof bounds, callback restrictions and exact-retry behavior.

Report vulnerabilities privately through the maintainer's GitHub security advisory channel. Do not include real device secrets, transfer codes, database URLs or player data in public issues.

Fuel's baseline validates authentication, current binding revocation, member access, epochs/revisions/input order, resource bounds and game-owned legal-action hooks. This is basic security/anti-cheat infrastructure, not a claim that arbitrary client results are trustworthy. Rules must enforce phase, turn, ownership, speed/range/economy and scoring constraints relevant to each game.

Device secrets are 32 random bytes. Only purpose/namespace-scoped HMAC-SHA256 verifiers are stored; separate server keys protect device and transfer domains. Short account-transfer codes are six distinguishable ASCII characters, expire in five minutes, and can bind only one candidate. Code normalization rejects Unicode lookalikes. Permanent guest accounts and active bindings have no server expiry.

The server chooses the ordinary transfer mode. Confirmed mode requires the issuing device to approve the exact phrase-matched request. Basic mode deliberately relies on possession of the live one-time code and binds B immediately. Share the code only with the intended device owner. Per-source and namespace-wide attempt limits, candidate proof verification and the live issuing binding check apply in both modes. The completion emoji are display data after authorization. Keep confirmed mode where policy requires owner approval and use `PairMode::Disabled` where ordinary transfers are forbidden.

Keep server keys outside database backups and Git. Preserve previous device keys during ordinary rotation via `previous_device_keys`; valid logins rehash to the new key. Rotation is not revocation. Do not discard old keys while un-upgraded permanent bindings still depend on them. Pending transfer codes may be reissued when the transfer key changes.

Candidate status and pending-proof retries use the same retained-key verification and rehash policy as active logins. A device-key rotation with retained keys does not abandon a linked transfer awaiting native activation.

Browser cookies are Secure, HttpOnly, host-only and SameSite=Strict; mutating requests require an exact allowed Origin. Native storage is an application-supplied OS-backed secure vault. Browser clearing or loss of the only device can still destroy access; Fuel does not recover accounts from public IDs. A new transfer candidate does not overwrite the previous guest.

Cookie slots are namespaced by the configured store namespace, not shared global names between applications. Browser selection retries use frozen public binding IDs and expected account checks; unknown outcomes must be reconciled before new private actions. SDK browser journals contain public selection metadata and deletion-operation proofs, never device secrets. Web Locks serialize record changes across tabs; storage failure is explicit. Native record ports must use actual OS secure storage and one serialized vault per record pair.

Deleting an account requires confirmation, expected owner and a saved random deletion proof. Its keyed status receipt survives for 30 days and reveals only the deletion outcome/public binding IDs. It is not a general account recovery secret. Old deleted binding IDs cannot bootstrap again. Deleting the current account does not erase another retained account's proof. Revoking the last active binding requires separate confirmation.

If the current account has an unresolved basic transfer, the client sends its exact candidate proof along with the current account's deletion request. Fuel serializes candidate retirement with redemption. It rejects deletion if the candidate already has a valid link. Redact both proofs from request logs.

Binding admission rechecks retired IDs after insertion within the same transaction. A deletion committed while binding access waited rejects the old proof and rolls back the new account or candidate binding; it cannot silently recreate a guest or prepare a transfer under a retired ID.

Public account actions are allowlisted independently from server effects. Sorted participant locks protect transfers; binding authority is revalidated after those locks and retained through short private delivery boundaries. Domain hooks receive copied JSON and bounded descriptors, not credentials or database/network handles. Game code must still validate legal quantities, generations, ranges and reward eligibility.

The application must provide HTTPS/WSS, database access controls, secret handling, proxy-level connection/header limits, game-specific deletion hooks and a plain-text chat renderer. The source-address limiter uses the socket IP; behind a proxy add trusted-source admission at that proxy. Fuel does not trust arbitrary forwarded headers.

Room event access has an intentional five-minute revocation delay. Issuance checks the current binding, profile and game authorization. A signed token remains sufficient for reading that existing stream until expiry even if the binding or permission is revoked. GET checks the signature, fixed token type and algorithm, issuer, namespace audience, read scope, timestamps, room, epoch and admission locally. A new admission gets a new stream. There is no database lookup, revocation list, remote key fetch or fallback to device authentication on this route. Never log or persist these bearer tokens. They grant no access to commands or other APIs.

Sockets revalidate before inputs and snapshots. No plaintext credential is accepted from database verifier columns. Database read compromise still reveals stored game/chat/progression data; HMAC does not make that data anonymous.

Only Fuel-owned data is purged by the default deletion route. The consuming application must include all additional data owners and provider obligations in its deletion workflow. No payment integration is implemented in this preview.

Browser Fetch Metadata also rejects cross-site/same-site API requests outside the same origin, including cookie preparation. An unrelated navigation cannot replace an existing Strict cookie merely because the browser omitted it on that request. Native clients without browser Fetch Metadata still require their own proof.

Explicit browser guest recovery replaces only a definitively rejected active proof through `auth/prepare?new=true`, under the same Origin/Fetch Metadata checks. Valid active proofs and the previous/candidate slots are preserved. Ordinary preparation and storage failures do not rotate existing proofs.

Reading browser selection does not mutate cookies, including rejected proofs. A rejected current binding exposes only its own public ID with null account metadata, so an explicit previous-account switch can still freeze its source. Removing that proof during an availability check would let later ordinary bootstrap create an unintended replacement guest.
