# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]
### Changed
- CI runs every integration test against a version matrix: SurrealDB 3.3.4 and 4.0.2 (pinned) and the nightly build. `scripts/test-integration.sh` takes the server binary from `SURREALDB_BIN`.
- The README's installation snippet now points at the current release.
- Over WebSocket, `set(_:value:)` and `unset(_:)` now define and remove the parameter on the server (`let`/`unset`), so SurrealQL the server evaluates on its own, such as functions and permission clauses, sees it. Variables are re-defined after a reconnect and copied into forked sessions. HTTP still sends them with each query.
- The CBOR decoder refuses what SurrealDB 4.0 refuses, rather than guessing: tags 0, 9 and 13 (datetimes, UUIDs and durations as text; servers send tags 12, 37 and 14), unknown tags, integers outside `Int64` (they used to become a `Double`), map keys that aren't strings or that repeat, NONE with a payload, range bounds outside tags 50 and 51, record id keys other than an int, string, UUID, array, object or range, decimals beyond 96 bits or 28 places, datetimes outside the years -262143 to 262142, points without two coordinates, and polygons without a ring. Sets drop duplicates, as the server does. A reply the client refuses fails its own request, and a live notification it refuses ends its own stream; the connection stays up for everything else.
- Encoding refuses a `.duration` whose text doesn't parse and a `.decimal` that isn't a valid decimal, rather than sending them for the server to reject. Datetimes outside the server's range fail to encode.
- `delete(_:where:)` now requires its predicate, as `update` and `upsert` do, so that leaving it out can't empty a table (source-breaking). `deleteAll(_:)` deletes every record in the table.
- `SurrealClient`, `SurrealSession` and `SurrealInteractiveTransaction` take the calls they share from two new protocols, rather than each declaring them: `SurrealScoped` has the calls that read and write records, and `SurrealSessionScoped` the rest of what a client and a session share. Call sites don't change.
- Typed decoding and encoding no longer go through JSON, which changes what a model stores. Through JSON, `Date` and `UUID` were written as strings and bytes as base64 text, record ids became strings, and datetimes lost their fractional seconds. `SurrealValue.decode(_:)` and `SurrealValue.fromEncodable(_:)` now convert directly, keeping `Date`, `UUID`, `Data`, `Decimal`, `SurrealRecordID` and `SurrealValue` fields as SurrealDB types. Record ids, UUIDs, durations and datetimes still decode into `String` fields as their text form, and text an earlier version stored still decodes into a `Date`, `UUID` or `Data` field. The JSON-based variants that take a `JSONDecoder`/`JSONEncoder` remain, deprecated.
  - Migrating a schema: a field defined as `TYPE string` refuses the new values (``Couldn't coerce value for field `created` … Expected `string` but found `d'…'` ``). Redefine it, for example `DEFINE FIELD OVERWRITE created ON person TYPE datetime;`, or make the Swift property a `String` to keep storing text.
  - Migrating data: records written earlier keep their text, so a table holds both kinds, and a comparison such as `created > d'2024-01-01T00:00:00Z'` passes over the text ones. Convert them once: `UPDATE person SET created = <datetime> created WHERE type::is_string(created);`, with `<uuid>` for a `UUID` and `encoding::base64::decode(…)` for `Data`.

### Added
- `SurrealWebSocketOptions.reconnectMaxDelay` caps the backoff between reconnect attempts.
- `version()` returns the server version, and `connect()` refuses servers outside 3.0.0 up to, but not including, 5.0.0 with `SurrealError.unsupportedServerVersion`. `SurrealClientOptions.checkServerVersion` turns the check off; the range is `ServerVersion.minimum`/`maximum`.
- `health()` checks the server's HTTP `/health` endpoint, over either transport.
- `info()` and `info(as:)` return the signed-in record user.
- `refresh(_:)` and `revoke(_:)` for record-access token pairs, and `authenticate(_: AuthTokens)`, which refreshes the pair when the access token has expired and returns the pair to keep. `AuthTokens.accessExpiry` reads the JWT's expiry, and `SurrealError.isTokenExpired` recognises an expired token over either transport.
- `reset()` clears the session's namespace, database, authentication and variables.
- Interactive transactions over WebSocket: `beginTransaction()` returns a `SurrealInteractiveTransaction` whose `query`, `queryRaw` and CRUD calls run inside a transaction held open on the server, until `commit()` or `cancel()`. `withTransaction { tx in ... }` commits on return and cancels on throw. Available on clients and sessions.
- `run(_:version:arguments:)` calls a server-side function by name, with a typed `run(_:version:arguments:as:)`.
- `api(_:method:body:headers:query:)` calls a `DEFINE API` endpoint through `api::invoke` and returns a `SurrealAPIResponse` (status, headers, body).
- `export(_:)` and `import(_:)` over the server's HTTP `/export` and `/import` routes, from either transport. `SurrealExportOptions` picks tables and definitions; a partly applied import throws the new `SurrealError.importFailed`.
- `insert(_:)` and `insertRelation(_:)` insert one or many records (or edges) in a single statement.
- `merge(recordID:with:as:)` and `merge(_:with:where:)` merge fields into records; `patch(recordID:_:as:)` applies JSON Patch operations (`SurrealPatchOperation`).
- `relate(_:_:_:content:as:)` creates edges, from one record to another or from each record in one list to each in another.
- Record ranges: `SurrealRecordRange` with `select(range:as:)`, `merge(range:with:as:)` and `delete(range:as:)`. `SurrealRange` can be built from Swift `Int64` ranges (`1...10`, `1..<10`, `5...`, `..<5`, `...5`).
- File references: `SurrealValue.file(SurrealFileRef)` for SurrealDB's file values (`f"bucket:/key"`, CBOR tag 55), which used to fail to decode. `SurrealFileRef` fields in Codable types map to it. The integration scripts start a server older than 4.0 with the experimental `files` capability; 4.0 has files without it.
- Live queries survive a reconnect: the client re-issues each query it started with `live(_:)`, with its bindings, after replaying the session, and the same `AsyncStream` carries on under the new query id. Streams used to finish on any drop.
- `liveOf(_:as:)` attaches a stream to a live query that's already running, such as one started with a raw `LIVE SELECT`.
- `SurrealDSL.liveDiff(_:where:)` builds a `LIVE SELECT DIFF`, whose events decode to `[SurrealPatchOperation]`. `SurrealPatchOperation` is now `Decodable` and gains `.change(path:value:)` for SurrealDB's text diffs.
- Connection status: `SurrealClient.connectionStatus` and `connectionStatusUpdates()`, an `AsyncStream<SurrealConnectionStatus>` of `.connecting`, `.connected`, `.reconnecting(attempt:)` and `.disconnected`.
- `cbor.2`, the CBOR dialect of SurrealDB 4.0. Over WebSocket the client offers the sub-protocols `cbor.2` and `cbor`; over HTTP it asks for `application/cbor; v=2` and sends it once a response arrives in it. Servers before 4.0 keep plain `cbor`. `SurrealClientOptions.negotiatesCBOR2` turns it off.
- `SurrealValue.sized(SurrealSizedNumber)` for 4.0's sized numbers: `i8`, `u8`, `i16`, `u16`, `i32`, `u32`, `u64`, `f16` (`SurrealFloat16`) and `f32`, in CBOR tags 180 to 188 on `cbor.2`. They decode into Swift's integer and floating-point types. Over plain `cbor` and JSON the client widens them, as the server does.
- The other value kinds of SurrealDB 4.0: `SurrealValue.date(daysSinceEpoch:)`, `.time(nanoseconds:)`, `.timestamp(seconds:nanoseconds:)`, `.interval(months:days:microseconds:)`, `.bigDecimal(_:)` and `.regex(_:)`, in CBOR tags 100 and 189 to 193 on `cbor.2`. `Date` fields decode a date or a timestamp, and `String` fields the text of any of them. Over plain `cbor` a date or timestamp is sent as a datetime and a bigdecimal that fits as a decimal, which a 4.0 server stores in a field of the original type; a time, an interval, a regex and a larger bigdecimal are sent as text for a cast (`<time>$t`), as all six are over JSON.
- Conformance with surrealdb-protocol v0.14.0: unit tests run its CBOR vectors (`cbor.yaml` as `cbor` and `cbor.2`, and `cbor2.yaml`), and CI runs its scenarios through `Conformance/Driver` against 3.3.4, 4.0.2 and nightly, over plain `cbor` and offering `cbor.2`. `scripts/fetch-surrealdb-protocol.sh` checks out the release; `scripts/test-conformance.sh` runs the scenarios.

### Security
- Fixed SurrealQL injection in generated queries. Predicate values (`Person.Fields.name == x`) are now sent as bound variables instead of being spliced into the statement; table and field names are always backtick-escaped; record-id operations (`select(recordID:)`, `create(recordID:)` and the rest) send the id as a bound value; and `SurrealValue.sqlLiteral` now escapes backslashes, so a value ending in `\` can no longer close its own string. `SurrealPredicate` gains a `bindings` dictionary, and `SurrealPredicateValue` now requires `surrealPredicateValue: SurrealValue` in place of `surrealPredicateSQL` (source-breaking for custom conformances).
- Added `SurrealQL.escapeIdent(_:)`, `SurrealQL.escapeFieldPath(_:)` and `SurrealQL.quote(_:)` for callers writing their own SurrealQL.

### Fixed
- `@SurrealModel` named each field after its Swift property, ignoring `CodingKeys` and keeping the backticks of a property such as `` `in` ``, so a predicate could name a field no record has: `Fields.firstName != "Ada"` held for every record, and `delete(_:where:)` with it emptied the table. Fields now name the key `Codable` stores, and a property that `CodingKeys` leaves out gets no field.
- After a WebSocket reconnect, a session whose stored token the server refused (an expired one, say) carried on signed out without a word: the client reported `.connected`, and requests and re-issued live queries ran as an anonymous user. The client now forgets the token, the session's calls throw the server's error until `signin`, `signup`, `authenticate`, `invalidate` or `reset`, and its live streams finish. `connect()` treats a refused token the same way, rather than failing.
- Geometries other than points decoded with empty coordinates: the server tags each point inside a line, each line inside a polygon, and so on. The client now reads and writes that form, and closes an open polygon ring as the server does.
- A record id in tag 8 as SurrealQL text (`person:⟨a b⟩`, `person:[1, 'x']`, `person:u'…'`) kept its key as raw text. It's now parsed.
- Over HTTP, a refused or failed connection threw a raw `URLError`. It now throws `SurrealError.connectionLost`, as WebSocket does.
- Live notifications that arrived before `live(_:)` had opened its stream were dropped. The WebSocket engine now holds notifications for live queries with no stream yet (up to 64 queries and 256 notifications each) and delivers them when one opens.
- An RPC error whose `cause` was NONE or a string failed to decode, and over WebSocket that closed the connection. Such errors now arrive as `SurrealError.serverError`.
- `update(_:content:)` with no predicate replaced every record in the table with the same content, and `upsert(_:content:)` with no predicate ignored the existing records and inserted a new one on every call. The `where:` argument is now required on both (source-breaking). `updateAll(_:content:)` and `upsertAll(_:content:)` replace every record in the table (`upsertAll` creates one if the table is empty); to keep the old `upsert` behaviour of inserting a record, call `create(_:)` instead.
- An invalid UUID string (CBOR tag 9) silently decoded to a new random `UUID()`. It now throws `SurrealError.invalidResponse`, as do other malformed tags that used to decode to an invented value (`NULL`, `""`, `0`, an empty set). A malformed value inside a response no longer reads as a missing result.
- `KILLED` live notifications were dropped because they carry no record, so a live stream whose query the server ended (`KILL`, `REMOVE TABLE`, lost access) stayed open forever. The stream now delivers a `.killed` event and finishes. `LiveEvent` gains a typed `record: SurrealRecordID?`; `recordID` is `""` for `.killed`.
- WebSocket requests could hang forever: `requestTimeout` only applied to HTTP, and cancelling the calling task didn't stop the wait. Requests now throw `SurrealError.timeout` after `requestTimeout` and `CancellationError` as soon as the caller is cancelled, on both transports. Over WebSocket, a call that changes the session (`use`, `signin`, `set` and the like) can't be called back once it is sent, so a cancelled one waits for the server's answer, for at most `requestTimeout`. The keepalive ping is bounded by the same timeout, so a peer that stops answering counts as a dropped connection.
- WebSocket reconnect limits never applied. `connect()` reported success for a dead host because it never waited for the handshake, so every reconnect "succeeded" and reset the attempt counter, and the receive and ping loops each started their own reconnect loop on a drop. `connect()` now waits for the server to answer an RPC `ping` (bounded by `requestTimeout`) and throws if it doesn't; a drop starts exactly one reconnect loop; and it stops after `maxReconnectAttempts`, with the delay doubling from `reconnectBaseDelay` up to the new `reconnectMaxDelay` (default 30 s).
- Datetimes before 1970 were clamped to the epoch when sent. They're now sent as floored seconds plus forward-counting nanoseconds, as the server does, and malformed datetime tags throw instead of decoding to `NULL`.
- Durations decoded as `""`. The server sends tag 14 as `[seconds, nanoseconds]`, and the SDK only read a string; it now decodes that form into the server's canonical text (`1h30m`), and sends `.duration` values in the same form. Malformed duration tags now throw instead of decoding to an empty string. A `.duration` whose text isn't a duration now fails to encode with `EncodingError` instead of being sent as tag 13 (a duration as text), which SurrealDB 4.0 refuses. New `SurrealValue.duration(seconds:nanoseconds:)` and `durationComponents` convert between the two.

## [1.0.0]
### Changed
- Renamed the Spectron client to Agent Memory: the library product and module `Spectron` is now `AgentMemory`, and the types it exports lose the `Spectron` prefix (`Spectron` → `AgentMemory`, `SpectronError` → `AgentMemoryError`, `SpectronTransport` → `AgentMemoryTransport`, and so on). Source-breaking for anyone on `v1.0.0-alpha.1`.

### Added
- Initial SurrealDB Swift client: core query builder, table/field modeller, transport protocol abstraction (HTTP/WebSocket), CBOR codec, and integration test harness.
- Engine and codec abstraction, plus the Agent Memory SDK.
- Typed `ServerErrorKind` enum taxonomy mirroring the server's `{code, message, kind, details, cause}` wire shape, with convenience booleans (`isTokenExpired`, `isInvalidAuth`, `isTransactionConflict`, `isNotFound`, `isAlreadyExists`, etc.) (#5).
- Multi-session support: one WebSocket connection can now multiplex multiple independent sessions (namespace/database/auth/bound variables), via `newSession()`/`forkSession()`/`closeSession()`/`sessions()`, mirroring `surrealdb.js`'s multi-session model. WebSocket only — HTTP throws `SurrealError.unsupportedFeature` (#6).
- `set()`/`unset()` on `SurrealQueryable` for client-side session-scoped bound variables (#6).
- Reconnect-replay mechanism restoring a session's namespace/database/auth after a WebSocket reconnect, fixing a pre-existing bug where that state was silently dropped (#6).

### Fixed
- `QueryErrorDetail` was silently dropping `kind` for per-statement query failures; it now carries `kind` and exposes `.typedKind` (#5).
- JSON wire codec was silently dropping the `session`/`txn` fields the CBOR codec already carried (#6).

[Unreleased]: https://github.com/surrealdb/surrealdb.swift/compare/v1.0.0...HEAD
