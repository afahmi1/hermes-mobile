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

## What changed and how to reproduce it

The first three ideas landed, along with clearing the validator on checkpoint replacement. The app still uses the same upload, send and resume protocols. In addition, file lookups start at the newest message, using a first window of 100 rows followed by windows of 1,000. Previously the reader shaped up to 1,000 messages oldest first even when the newest message named the file. This only changes file lookup order. Titles and other single-page readers keep their chronological order.

### Local measurements

On frostbyte, 2026-12-14, with a temporary Hermes database containing 1,000 earlier replies and one new photo, the same request was run against both bridge trees. The JPEG is deterministic random RGB, 2400 by 1600, quality 94, with a rotation tag. The bridge output is an upright 800 by 1200 JPEG. Times measure the bridge handler writing to memory. They exclude the network and phone decode.

| Measurement | Starting bridge | Updated bridge |
|---|---:|---:|
| First inline body | 4,197,678 bytes | 553,245 bytes |
| Reopen with cached bytes | 4,197,678 bytes | 0 bytes, HTTP 304 |
| First preview, one observation | 31.46 ms | 64.44 ms |
| Repeated inline request, median of 15 | 30.89 ms | 5.38 ms |
| Conditional reopen, median of 15 | 30.94 ms | 5.21 ms |
| Original file request, median of 15 | 31.49 ms | 5.56 ms |

The first resize cost about 33 ms extra before transfer in this run. It saved 3,644,433 bytes on the first transfer. A slow link benefits more than a fast LAN. An old attachment can need one extra database page. Results are fixture-specific.

`Tests/ClientCacheTests.swift` saved a repetitive 12-message snapshot of 29,420 JSON bytes in 399 bytes using LZFSE, excluding filesystem allocation. The saved size varies by timestamp and key order. A fresh ChatModel sent the validator, received a bodyless 304 and then requested older messages at offset 83. The original client failed the fixture's required If-None-Match check. Trimming a page removes the validator so the rest can be fetched on the next connection.

In a two-device local Worker simulation, the first device stalled for 100 ms. The second device's median acknowledgment across five runs went from 102.301 ms to 0.065 ms. This measures scheduling with a stubbed device, without Apple delivery. The regression test holds the first request open and checks ordering, retries and the four-device bound without a time threshold.

Run from the Prometheus root in Bash with Hermes installed. The media benchmark uses the SessionDB fixture writer. The application also supports the newer store reader.

```bash
source Bridge/hermes-python.sh && hermes_python
base=$(mktemp -d)
git archive 6ee6687 Bridge Relay | tar -x -C "$base"
"$PY" Benchmarks/chat_tiles.py --bridge "$base/Bridge"
"$PY" Benchmarks/chat_tiles.py
HM_SWIFT_SUITE=ClientCache bash Tests/run-swift.sh
node --test Relay/tests/relay.test.mjs
node --input-type=module - "$base" <<'JS'
for (const root of [process.argv[2], process.cwd()]) {
  const {default: worker} = await import(root + '/Relay/worker.mjs');
  const times = [];
  for (let n = 0; n < 5; n++) {
    const env = {DEVICES: {idFromName: id => id, get: id => ({fetch: async () => {
      if (id === 'stall') await new Promise(resolve => setTimeout(resolve, 100));
      return new Response();
    }})}};
    const start = performance.now();
    const messages = ['stall', 'fast'].map(id => ({body: {id}, attempts: 1,
      ack() { if (id === 'fast') times.push(performance.now() - start); }}));
    await worker.queue({messages}, env);
  }
  console.log(times.sort((a, b) => a - b));
}
JS
rm -r "$base"
```

For the simulator check, build the Debug app, put 46 rows from `Benchmarks/chat-scroll/fixture.py` in its Documents folder and replace sample.jpeg there with the preview from `Tests/test_chat_tiles.py`. Launch with `-HMDemo 1 -HMOpenChat default/demo-thermocline -HMNoWhatsNew 1 -HMDemoDir <Documents>`. The iPhone 18 Pro simulator on iOS 27.2 displayed the portrait tile after row 46. Demo mode returns the fixture bytes locally. HTTP negotiation is covered separately by the handler and Swift localhost tests.
