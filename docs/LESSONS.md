# Lessons from builds 56 to 63

Short rules learned from real bugs in long chats, landing, model switching and releases. Read this before a
performance pass, a scroll or landing change, or a release. Each line is the rule; the cause is in brackets.

## Performance (builds 56 to 62)

- **Pull the phone's crash and hang reports first**, symbolicate them with the archive's dSYM, and account for every
  app function in them before fixing anything. (Benchmarks and cosmetic theories, such as blaming the glow, came first
  and were wrong; the main-thread stack named the composer.)
- **Anything proportional to text length must be cached, capped or debounced**: measuring, link detection, persisting.
  (The composer measured a 200 KB draft on every layout pass: about 2 s per pass. Drafts over 1,200 UTF-16 units are no
  longer measured.)
- **Never write view state per scroll frame.** Write only when a threshold flips. (A Latest button that stored the
  scroll distance rebuilt the whole chat screen 60 times a second.)
- **Lay out each message once.** App-wide caches of built text and heights keyed by content; TextKit 1
  (`UITextView(usingTextLayoutManager: false)`) for read-only prose; link scans only when needed.
- **120 Hz needs `CADisableMinimumFrameDurationOnPhone`** in `Info.plist`, or ProMotion phones stay at 60 Hz.
- **Measure with the harness** (`-HMDemo 1 -HMDemoLong 300 -HMPerfScroll 1`, results in `Documents/perf.json`) before
  and after a fix, and revert any speculative change that shows no gain.

## Landing on the last message (build 63)

- **Log the real scroll geometry once** (`-HMLogGeo 1`) and check that your formula reads 0 at the bottom. The correct
  gap is `contentSize - (contentOffset.y + contentInsets.top + containerSize)`. (Leaving out the top inset skewed every
  threshold by about 170 pt, so chats opened on blank space.)
- **Anchor to the bottom for size changes while following the latest message.** (`.top` kept the old content's end
  when a fresh page or measured rows came in shorter.)
- **Reproduce with real data and the real open path**: `-HMDemoFile` with a page exported from the Mac,
  `-HMOpenChatAfter` so the chat is pushed after the list shows, `-HMShrinkAfter` to shrink rows after landing. A fix
  that passes only on uniform demo rows is unverified.
- **One landing scroll per open**, not several delayed retries. (Stacked retries made every chat open slow.)

## State and precedence (build 63)

- **A setting that exists per message and per chat needs a precedence by time**, written down and tested in both
  orders. (A message queued before a model switch re-applied the old model when its turn started. The bridge now
  records when the picker last changed a chat, `picked_after`, and an older admission keeps the newer choice.)
- **Judge staleness where the message waits** (the phone's outbox), not where it arrives.
- **Show a warning only for the real condition.** (The orange fallback sign fired for an ordinary "you just switched"
  state; it now needs `fallback_active`.)

## Delivery engine (build 65)

- Never `await` while holding a `threading.Lock` on the event-loop thread. The holder suspends, another coroutine blocks the loop on the same lock, and every live reply freezes until a restart. `test_queue_audit` parses the engine and fails on any await under `TURNS_LOCK`.
- Settle an optimistic row against Hermes's own row by content and time, at every insert point. Matching by id alone showed queued messages twice once their turn started.
- Only a guide answers an open question; a queued message never does.
- Save the outbox before any network call, so a phone killed mid-send still knows the attempt.

## Tests that earn their place

Test behavior, not source text. A test that greps a file for an exact line breaks on harmless rewording and proves nothing the behavior test doesn't. The install script is checked by running it (`test_install_env`), not by matching its text. The one structural check kept is the lock rule above, because a deadlock can't be caught reliably by running it.

## Delivery (builds 56 to 57)

- **A cancelled admission is not success.** Reusing its id answers 409 `submission_reused`; a turn that is reconnecting
  answers 503 so the phone retries instead of ending the reply.
- **Queued and guiding messages stay visible in the chat until Hermes shows them.** Every way a message can leave the
  tray must leave something visible. The contract is [delivery.md](delivery.md).

## Releases

- **Release notes say whether something was broken.** Repairs are `WhatsNewItem.fix` and list under Fixed;
  `Tests/ChangelogTests.swift` fails a repair-worded line that isn't marked. (Build 61's "Long chats scroll at full
  speed" read like a feature; it was a regression fix.)
- **Write the changelog and version bump before the final test run**, never after. (Build 57 shipped a What's new line
  over the 64-character limit.)
- **Any `didSet` that writes to disk must be O(1) or debounced**, with a flush on every exit path (send, close,
  background, memory warning). (A huge draft was written to disk on every key press.)
- **Deploy the bridge only when idle, then read the version back.** HTTP 200 from `/m/ping` is not proof the new code
  is running; see [setup.md](setup.md#after-updating-new-code-a-hermes-update-a-pulled-pr).

## Pre-release checklist

- [ ] Phone crash and hang reports pulled and empty since the last build, or explained
- [ ] Open the longest real chat, with a large draft, from the list: lands on the latest message
- [ ] Scroll the longest chat top to bottom: no frame over 100 ms in the harness
- [ ] Repairs marked as fixes in What's new
- [ ] Version bumped, then both suites run last
- [ ] Bridge deployed only when idle on every machine, then version and health read back
