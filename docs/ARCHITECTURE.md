# Architecture

| Owner | Responsibility |
|---|---|
| Game rules | Pure account/economy and gameplay hooks, legal actions, turns/phases, ticks, private projections and product schemas |
| Room | Serial candidate state/effects, viewer revision, bounded receipt log, connection generation, input sequence and saving backpressure |
| Sessions | Bounded room registry, codes, public listing, matching and trusted parties |
| Store | PostgreSQL identity, device transfer, progress, result receipts, leaderboard, ratings, rate counters, optional chat and analytics preference |
| Handler | HTTP/long-poll/WebSocket boundary, cookie/header authentication, Origin checks, input bounds and revalidation |
| SocketServer | Shared bounded frames, peer admission, ordered delivery and cleanup for canonical and compatible wire adapters; see [transport contracts](TRANSPORT.md) |
| Optional Questmetry | Allowlisted product events, pseudonyms, bounded RAM-only admission and single-attempt delivery |
| Runtime | Shared HTTP/tick/cleanup lifecycle, FIFO effect workers, analytics scheduling and drain/health |
| Dart / Flutter / Flame | Networking and recovery / platform lifecycle / presentation |

Trusted issuer redemption optionally uses a Store-configured `LoginAuthorizer`
inside the account/grant transaction before a new binding. The application owns
factor policy and security state; Fuel owns activation, grant/retry authority and
independent durable attempt admission. See [trusted login](TRUSTED_LOGIN.md).

## Storage contract

Independent applications may compose prebound Runtime listeners in one process. Each retains its own namespace, sessions, origins and identity owner; the process coordinates signals and observes every listener's bounded shutdown completion before closing stores. This is local composition, not multi-instance routing. A trusted ranking reader may expose an explicitly designed public board across local namespaces while retaining source-qualified score ownership. See the [API lifecycle and ranking contracts](API.md).

All active gameplay is RAM-only for every mode. No snapshot, command journal or checkpoint restores a session after restart. PostgreSQL stores permanent identity/bindings, progress, result receipts, scores, aggregate-rating source results, technical transfer state/rate counters, configured chat and the account analytics preference. Pending analytics payloads live only in RAM and can be lost. Fuel 0.3.15 omits the historical outbox from schema setup. Existing queues remain inert until deliberately retired by their database owner. PostgreSQL does not store object positions or the current turn.

A session has a random process-local ID and epoch. An unknown old session returns `session_lost`. A connection generation fences replaced sockets. Input sequence acknowledges transient inputs; it is not a persistent reward receipt.

Commands are scoped to actor + room epoch + ID. The same ID/revision/payload returns the original reply while retained (256 receipts per room). A changed payload conflicts. After eviction, the old expected viewer revision rejects the old action, including after leave/rejoin. Ordinary rooms retain per-actor high-water marks for up to 1,024 distinct admissions. Shared late-join rooms evict a departing actor's replies and counters on leave. One room-wide lower bound starts later admissions above retired revisions and receipt cursors. This bounds viewer bookkeeping by occupied seats. Do not change the ID or revision to retry an uncertain intent.

Fuel builds each private projection on its own deep copy before committing a candidate. The serialized projections determine visible changes and supply subsequent snapshots. Ordinary snapshots check membership, authorization and any supplied socket generation. HTTP event reads instead use an issued capability for one admission. Comparison and subscription share the room mutex. Advancing a personal revision closes its shared signal channel, waking all waiting bindings. Readers release all locks before waiting, then fetch the latest projection from RAM. Leaving or retiring a room ends its streams. Handler shutdown wakes pending requests. Keep projections deterministic from state and actor. Put changing values in authoritative state.

Game code receives cloned JSON so failed rule validation cannot partially mutate stored state. All mutation of one room is serialized. Independent rooms do not share a gameplay lock. Game rules and projections must be fast, nonblocking and free of external side effects.

## Resource limits

Games can configure absolute room and invite age independently with `ttl` and `invite_ttl`. Passing nil disables the corresponding age check. An invite remains an admission capability while its room is joinable. Idle cleanup and capacity limits still apply, and restart still loses all active sessions.

Persistent operations use sorted participant row locks, then binding revalidation, exact receipt lookup and pure domain execution. An exact retry returns before refreshing/applying game state. Progress, scores, notifications and the original receipt share one transaction. After successful commit, optional analytical copies are offered to the RAM sender without waiting for analytics admission or delivery. They are not part of the business commit and exact receipt retries do not regenerate them. A public action cannot select the server-only effect domain. AccountTransaction copies its descriptors and rejects undeclared business accounts; invalid/excess telemetry descriptors are dropped. Terminal receipt summaries remain readable after subsequent ordinary operations.

Guild membership is a nullable reference on the account. The actor and declared participants lock first. A guild operation then locks one namespace-scoped guild row. Seat counts and eligibility use fresh statements after the lock at the default PostgreSQL READ COMMITTED isolation level. The guild, account progress and receipt commit together. No session or other online player is required. All membership writers, including account removal, use this order. Keep guild decisions in the transaction and room simulation in RAM.

Each room retains at most1,024 pending effects by default, one in flight, with stable epoch-qualified IDs and frozen occurrence/privacy revisions. Saturation rejects the candidate state atomically rather than evict accepted work. DB work holds no room/global registry mutex. Unrelated rooms continue while one account is locked. A departure cannot enter new gameplay while its accepted effects remain pending. The RAM notification log is bounded by64 entries and16KiB; durable history is separately capped by100 entries/480KiB per response and persists until account deletion.

Worker completion schedules the next eligible heads through the same bounded, round-robin pump. Periodic discovery still finds new work and delayed retries; completion does not bypass FIFO, retry deadlines or shutdown.

Defaults: 1,000 rooms; eight simultaneous memberships per account created through the registry; 2,000 waiting ticket entries and 2,000 retained matched outcomes; five-minute ticket/outcome/cancellation horizon and invite codes; six-hour room TTL; 256 long polls, one per binding; 128 sockets; 64 KiB HTTP body; 16 KiB assembled WebSocket message. Empty settled rooms are reclaimed promptly; unsaved results are retained. A socket uses a 4 KiB receive buffer and one serial writer with a three-second write deadline. Full snapshots coalesce naturally at the writer; reliable events require resync on gaps.

Chat defaults: 2,000 RAM channels, 50 messages per channel, 24-hour TTL, 2,000 input bytes per message. Optional persisted history for any configured channel kind is trimmed per channel and by TTL cleanup. Mutes are limited to200/account; reports require retained-message access, allowlisted reasons,12/day/reporting account,100,000/namespace and seven-day cleanup. Configure application admission and total PostgreSQL storage capacity as well as these limits.

Guest creation is capped before insertion (default one million permanent accounts per namespace, plus per-source/global issuance budgets). Existing guests are never evicted to create space. Database failures return unavailable; there is no empty file-store fallback.

## Membership and matching

Public join rechecks listing and room capacity. Code/link join uses the same member admission. Manual rooms support PvP/co-op capacities, readiness and late-join policy. FIFO automatch pairs compatible modes; trusted `match_party` admits parties as indivisible units when they fill the requested capacity. Game code must validate each party member's consent before calling that library API; public clients cannot submit arbitrary account lists.

A matched ticket wins over subsequent cancellation and returns the same room during the retained horizon. Waiting cancellation or account deletion removes the whole waiting party. An already-full party starts immediately; multiple smaller parties are packed in FIFO order without splitting them. One account cannot queue twice across modes. After a room ends or the player leaves, a new ticket generation can start while the old outcome remains retryable. Leave/disconnect/reconnect remain distinct; merely losing a socket does not delete a membership.

Ticks begin after the first accepted action/input or after all capacity slots are ready. A waiting lobby is not started by a no-op global scheduler tick.

## Fixed decisions and trade-offs

Names belong to the game. Optional NameDictionary consumes one version1 shape: `{"version":1,"fallback":"en","separator":" ","locales":{"en":[["Quiet","Bright"],["Fox","Star"]]}}`. Ordered groups are joined after deterministic seed-based choice; locale falls back explicitly. The game controls its words, seed, uniqueness policy and scoreboard presentation. Fuel never invents a game-specific naming policy.

PostgreSQL-only and RAM-only active sessions are intentional limits, not missing database adapters. This release supports one backend instance. Sharing PostgreSQL does not make session routing, matching, global chat or RAM budgets multi-instance safe.

Multi-instance support will require hard player-to-instance database stickiness and routing. It will still not allow cross-instance sessions or players to interact across instances. Scale-down requires explicit player movement/draining, and scale-up will not automatically unload old instances. Those are independently tracked in the roadmap.
