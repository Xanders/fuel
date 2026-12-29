# Changelog

## 0.5.0 — room event access

Pair Fuel and the Dart SDK at 0.5.0 for HTTP long polling. A separate authorized request issues five-minute read tokens. Each event request verifies its token locally and waits on changes to one player’s RAM view. Previously issued tokens can read that stream until expiry after revocation. The snapshot format and WebSocket authentication are unchanged.

## 0.4.3 — WebSocket snapshot delivery

The session writer reuses the current private projection during frame encoding. Every send still checks credentials, progress and connection generation. A normal peer close received during a delayed account check can now be acknowledged by the single writer. No new protocol version, client upgrade or migration is required from 0.4.2.

## 0.4.2 — persistent guilds

Account actions and server effects can now update progress and shared guild state in one PostgreSQL transaction. A player belongs to at most one guild of one to six members. [Guild operations](docs/API.md#persistent-guilds) use the existing action and receipt protocol. Run the additive schema upgrade before starting the new binary.

## 0.4.1 — shared fields and room tick control

Configured shared modes can admit up to 50 simultaneous members. Shared rooms with late joining recycle departed seats past 1,024 distinct accounts. Viewer revisions and reliable cursors can jump on admission. Treat them as opaque decimal strings. A saved command from a departed seat cannot run again with its old revision.

Use `Rules.tick?` to pause a field while admission and background services continue. Opt into `RealtimeRules` to sample the latest movement per connected actor once per tick while discrete actions run immediately. Fuel computes each private projection once per published candidate and serves snapshots from the corresponding serialized view. See [shared sessions](docs/API.md#shared-fields). Health now includes process uptime in seconds.

## 0.4.0 — basic and confirmed device transfer

Set `Store.new(..., pair_mode: Fuel::PairMode::Basic)` to redeem a six-character code in one action. The new binding and a shared completion notice commit together. Confirmed transfers still require the issuing device to approve the exact phrase-matched request. Both modes check the current issuing binding before completion. The default remains confirmed. Existing pending rows without a recorded issuer must be reissued. Use SDK 0.4.0 for basic transfer. See the [upgrade and rollback steps](docs/MIGRATION.md#device-transfer-at-040).

## 0.3.15 — allow retirement of the legacy analytics outbox

Schema setup no longer creates, alters or indexes `fuel_outbox`. Existing tables and rows stay in place until the database owner performs an authorized cleanup. Account opt-out and its revision are still stored in PostgreSQL. The RAM sender and the HTTP/SDK contract are unchanged. See the [cleanup and rollback precautions](docs/SOCIAL.md#upgrading-an-existing-durable-sender).

The room and invite age options, server-side `SessionPresence` rule overloads, and offline seat retention hook from the 0.3.8 maintenance branches are now available in the release. Existing age limits and rule behavior remain the defaults.

## 0.3.14 — best-effort RAM-only analytics

Questmetry now uses bounded process-local buffers and single-attempt delivery, with no durable outbox writes, restart replay or business-transaction coupling. Account/result events are offered after successful commit; telemetry-only milestones no longer consume business effect capacity or create durable receipts. Overflow, schema/admission failure and unavailable delivery may lose analytics without rolling back gameplay. Analytics does not gate process replacement/shutdown.

Stored account opt-out still works without an adapter and stops new admission, including delayed requests first received after opt-out. Accepted RAM tail may finish; opt-out neither purges/scans buffers nor waits for delivery. Old SQL rows remain inert and untouched by adapter/consent changes. See [adoption and rollback precautions](docs/SOCIAL.md#upgrading-an-existing-durable-sender) before changing an existing consumer. No migration, dependency or HTTP/SDK wire change; SDK0.3.7 remains compatible. Custom Crystal `enqueue(connection,...)` callers must move to post-commit `emit`; milestone settlement receipts are removed. Historical release entries below describe their original delivery contracts.

## 0.3.13 — trusted login authorization before activation

An optional Store `login_authorizer` validates server-owned step-up policy before a new trusted-login binding is inserted. Its database writes, grant consumption and binding activation commit together. Exact successful retries revalidate the active proof without consuming a factor again. Configured policy adds a durable per-account admission budget outside activation rollback. No new authentication store, factor algorithm, migration, dependency, HTTP/SDK flow or change to ordinary device transfer is included.

## 0.3.12 — retirement checks after concurrent deletion

Guest bootstrap and device-pair preparation recheck retired binding IDs after insertion, inside the same transaction. Deletion may commit while binding access waits; admission now rejects that retired proof and rolls back any new account or candidate binding. The existing trusted-login admission already performs this recheck. No migration, SDK, wire or dependency change; wire-compatible with SDK0.3.7.

## 0.3.11 — configurable canonical snapshot interval

`Handler.new(..., socket_interval: 500.milliseconds)` forwards a positive `Time::Span` to the shared WebSocket server. The default remains 100 ms; zero and negative intervals raise `invalid_limit`. Games can reduce periodic full-snapshot traffic without replacing private transport internals. Game ticks, HTTP commands, reliable events and SDK wire formats are unchanged. No new migration or dependency; wire-compatible with SDK0.3.7. This setting is a traffic/latency trade-off, not a guarantee against downstream buffering.

## 0.3.10 — identity embedding entrypoint

`require "fuel/identity"` loads the same Store and supporting primitives without
the canonical game HTTP Handler/Runtime. This avoids a Crystal 1.22.1 code-generation
failure when embedding a separate HTTP service without constructing game handlers.
Full `require "fuel"` remains unchanged; no wire, schema or SDK compatibility change.

## 0.3.9 — trusted issuer login

Distinct trusted server enrollment and five-minute one-time login grants, with
durable attempt budgets, exact retained-proof reconciliation and ordinary Fuel
bindings/revocation afterward. No public issuer routes or master binding; ordinary
owner-confirmed transfer is unchanged. Additive migration 006; enrollment receipt
tombstones survive deletion.

## 0.3.8 — prompt FIFO settlement

Completed workers schedule the next eligible FIFO heads through the existing bounded, fair runtime scheduler. Queued events and results no longer wait a discovery interval after every fast commit. Per-room ordering, worker limits and retry delays remain intact; a stopped runtime cannot schedule more effects. Wire-compatible with SDK0.3.7, with no database migration or new dependency.

## 0.3.7 — device handoff without reconnect contention

Canonical room sockets now send `connection_replaced` before detaching a displaced connection. SDK0.3.6 yields automatic reconnection while retaining the room for explicit reclaim. Transient inputs on the displaced socket do not race the single writer's notification. Other authorization and IO failures still fail closed.

Browser selection reads no longer clear rejected cookies. A rejected current proof exposes its public binding ID with null account metadata, preserving explicit previous-account selection and preventing ordinary startup from creating an unintended replacement guest. Explicit new-guest recovery remains unchanged. No database migration or new dependency.

## 0.3.6 — explicit browser guest recovery

`auth/prepare?new=true` replaces an existing active browser proof only when authentication definitively rejects it. A valid proof, retained previous account and transfer candidate survive. Ordinary preparation and database failures never rotate a proof. This enables SDK0.3.5's explicit browser new-guest action after revocation; no schema change is required.

## 0.3.5 — account consent without an analytics adapter

Analytics consent remains available when optional delivery is not configured. The account store owns the revisioned choice and retained outbox purge; `Questmetry#enabled` delegates to that same transaction and delivery fence. The HTTP endpoint no longer rejects this account operation as `not_configured`. Event submission still requires an adapter. Wire-compatible with SDK0.3.4.

## 0.3.4 — composable listeners and ranking pages

- `Runtime.listen` serves a prebound listener without installing process signals. Shutdown closes admitted and pre-authentication sockets and joins admitted requests and workers within a bounded deadline. A timeout is an explicit failure, never permission to close storage still owned by unfinished work.
- Authenticated leaderboard pages include the player's own rank and best score outside the requested Top N. A trusted server reader can provide an application-defined public ranking projection through the same authentication and validation boundary. Existing leaderboard arrays remain unchanged.
- Optional client product events use an explicit UI-event allowlist, current consent revisions and the existing bounded Questmetry outbox, without creating gameplay operations. Authoritative result events remain server-only.

## 0.3.3 — long-poll presence

- Long-poll admission refreshes player activity once. Subsequent server-side checks preserve credential, membership and game authorization checks without renewing presence for a disconnected HTTP client. Ordinary snapshot requests still refresh activity. Wire-compatible with SDK 0.3.0.

## 0.3.2 — private settlement publication

- Analytics-only effect acknowledgement no longer advances an unrelated viewer's revision when its projection and visible metadata are unchanged. Effect receipts notify their actual recipients; clearing visible saving backpressure still notifies all members. Wire-compatible with SDK 0.3.0.

## 0.3.1 — final snapshot after late input

- A transient input arriving after room completion leaves the result unchanged and sends a fresh authorised final snapshot. It no longer closes a valid connection merely because the client's previous snapshot was active. Lost epochs and authorization failures still fail closed. Compatible with SDK 0.3.0.

## 0.3.0 — shared account and service runtime preview

Pure AccountRules/AccountTransaction with sorted participant locking, durable public/server effect receipts, terminal summaries and bounded HTTP recovery. Shared mode admission, private projection checks, FIFO effects/backpressure and Runtime lifecycle/drain/health replace consumer service loops. Namespaced cookies, exact browser selection retries, deletion proof/status/tombstones, mutes/reports and privacy-revision-aware Questmetry delivery. Development API changes require coordinated server/SDK updates; PostgreSQL-only, RAM sessions and single-instance limits remain deliberate.

## 0.2.0 — transport adoption preview

Reusable bounded socket engine and process-local limiter, shared by canonical and compatible wire adapters. Adds account/global admission, strict bounded frame assembly, ordered reliable queues and account fanout. Canonical admission no longer invalidates a room connection on a rejected handshake; idle peers continue receiving snapshots. Public canonical wire shapes, PostgreSQL schema and credentials are unchanged.

## 0.1.0 — development preview

Initial Crystal framework: permanent guest identity and owner-confirmed transfers; RAM sessions and four join flows; HTTP/long-poll/WebSocket; persistent results, leaderboards/outcome ratings; optional chat history and Questmetry; dictionary name generation. Initial public API is experimental.
