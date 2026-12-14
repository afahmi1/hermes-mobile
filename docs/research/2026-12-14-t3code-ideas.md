# What to borrow from T3 Code for Prometheus

Local source comparison on 2026-12-14. T3 paths are relative to the t3code checkout at 47dcfcb6ec. Prometheus paths describe the starting point at 6ee6687. Ranking is by what someone opening a chat on cellular would notice. The measurements below use local fixtures.

## 1. Reopen an unchanged chat without transferring the page again

T3's `packages/client-runtime/src/state/threads.ts` persists a projection with its sequence and history cursor. It seeds afterSequence from that snapshot. `apps/mobile/src/connection/environment-cache-store.ts` discards corrupt records. `apps/mobile/src/persistence/mobile-database.ts` keys SQLite cache entries by environment, kind and key, with a schema version. The size, age and count eviction there applies specifically to pull requests. Web settings use versioned local storage in `apps/web/src/clientPersistenceStorage.ts`.

Prometheus already has a protected, per-login 12-chat cache in `App/Sources/InboxCache.swift`. Each page is capped at 1 MiB by dropping older rows. `App/Sources/ChatModel.swift` restores a guessed offset of 100 and infers earlier history from the number of visible messages. `App/Sources/API.swift` and `Bridge/hermes_mobile_bridge.py` support If-None-Match, but the validator dies with the model.

Keep the validator and raw paging state together on disk, only for a complete first page. A matching 304 saves a download and a second decode. Hidden tool rows must not hide earlier conversations. Compress large snapshots within the existing uncompressed limit to reduce storage. An old or trimmed snapshot still needs an unconditional read.

## 2. Size images for the chat and keep originals for zoom

T3's `apps/server/src/attachmentStore.ts` incorporates a hash of the bytes into attachment identity. `apps/mobile/src/lib/videoThumbnails.ts` serializes extraction and caches up to 32 frames. `apps/mobile/src/lib/attachmentDownload.ts` uses disposable cache directories. `apps/web/src/state/attachments.ts` connects to the shared client runtime. These are useful patterns for a Prometheus-specific still image preview.

In `App/Sources/Views/ChatView.swift`, TranscriptImage downloads an original, decodes to 1200 pixels and fetches the original again for zoom. `Bridge/bridge_transcript.py` hashes paths, so overwriting a file can leave the same digest. `Bridge/hermes_mobile_bridge.py` verifies chat membership on every download and supports byte ranges.

Request an optional 1200-pixel tile on the same authorized GET. Use a bounded cache and revalidate the actual representation. Never reuse a path digest as proof of unchanged bytes. Keep animation, file export, full screen and seeking on the original path. A bridge ignoring the hint still delivers a usable original. This cuts cellular bytes and avoids writing another copy of private photos to disk.

## 3. Isolate slow notification destinations

T3's `infra/relay/src/agentActivity/AgentActivityPublisher.ts` bounds concurrent fanout. `ApnsDeliveryQueue.ts` signs expiring jobs and `ApnsDeliveries.ts` claims jobs through `DeliveryAttempts.ts`. The earlier reference under `repo-notes/backlog/t3code-relay-reference/` informed the existing encrypted relay.

Prometheus `Relay/worker.mjs` already checks receipts, splits urgent work, and budgets exponential retries. `Relay/wrangler.jsonc` batches ten ordinary jobs. A single ten-second timeout in `Relay/apns.mjs` can hold up all later devices. Bound parallelism across different devices while retaining order per device and each job's own retry decision. This should get unrelated alerts through sooner during a partial outage.

## 4. Keep bounded replay and explicit recovery

T3's `apps/server/src/orchestration-v2/ThreadStream.ts` uses a snapshot when event or byte limits are exceeded or the cursor exceeds the high-water mark. `LiveStreamBudget.ts` bounds retained live events while replay runs. `apps/server/src/persistence/OrchestrationEventStore.ts` reads sequenced ranges. `packages/client-runtime/src/state/boundedThreadSnapshotHttp.ts` opts into compact IDs and deduplicated bodies. The server returns paging metadata with the projection.

Prometheus `Bridge/bridge_turns.py` already bounds SSE batches and replay retention, and issues checkpoints with pending questions, approvals and terminal state. `App/Sources/StreamRecovery.swift` and `App/Sources/ChatModel.swift` recover using the epoch and transcript. Keep that path. Clear a prior page validator when a checkpoint installs different rows. A cursor for a stale page must never suppress recovery. A durable second event store would duplicate Hermes state.

## 5. Preserve resumable uploads and use opt-in formats

T3's `apps/server/src/assets/AttachmentUpload.ts` checks streamed byte counts. `apps/mobile/src/lib/composerAttachmentUploadQueue.ts` checks server file limits and exposes retry. `packages/contracts/src/orchestrationV2.ts` carries schema versions and optional identity fields.

Prometheus `App/Sources/BackgroundUploads.swift`, `Bridge/bridge_uploads.py` and `Bridge/bridge_digest.py` already resume by offset, verify SHA-256 and reuse digests. Keep originals and the existing outbox. No eager upload from a draft. Use existing capability flags for required features and an ignorable header for a smaller representation. Old clients continue to receive originals.
