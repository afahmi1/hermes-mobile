import Foundation

/// One build's changes. Keyed by build number (CFBundleVersion): every TestFlight build is "1.0".
struct WhatsNewRelease: Identifiable, Equatable {
    let build: Int
    let items: [WhatsNewItem]
    var id: Int { build }

    /// Stable across process restarts; a changed list in a rebuild gets one new showing.
    var fingerprint: String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for item in items {
            for byte in (item.symbol + "\u{1F}" + item.text + (item.isFix ? "\u{1D}fix" : "") + "\u{1E}").utf8 {
                hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
            }
        }
        return "\(build)#" + String(hash, radix: 16)
    }
}

/// A change: an SF Symbol and one short line. A fix (`.fix("...")`) is listed under Fixed, never dressed up as a
/// new feature: "Long chats scroll smoothly again" is a repair, and the notes should say so.
struct WhatsNewItem: Identifiable, Equatable {
    let symbol: String
    let text: String
    var isFix = false
    var id: String { text }

    static func fix(_ text: String) -> WhatsNewItem { WhatsNewItem(symbol: "wrench.and.screwdriver", text: text, isFix: true) }

    /// Words that mean "something was broken". A line using them must be a `.fix`, so the test suite catches a repair
    /// written up as a feature.
    static let repairWords = ["fixed", "fixes", "no longer", "crash", "freeze", "froze", "lag", "again", "never lost",
                              "bug", "broken", "stuck", "blank"]
    var readsLikeRepair: Bool { let t = text.lowercased(); return Self.repairWords.contains { t.contains($0) } }
}

/// The changelog. Shows once, over the chat list, on the first open of a newer build; always reachable from Settings.
enum WhatsNew {
    static let seenKey = "hm.whatsNew.seenBuild"
    private static let fingerprintKey = "hm.whatsNew.seenFingerprint"

    /// Newest first. Add a release at the top for each build that changes something you'd notice.
    static let releases: [WhatsNewRelease] = [
        WhatsNewRelease(build: 104, items: [
            WhatsNewItem(symbol: "person.crop.circle", text: "Edit what a bot knows about you, one fact at a time"),
            WhatsNewItem(symbol: "bookmark", text: "Its memory and personality can be edited too"),
            WhatsNewItem(symbol: "hand.tap", text: "Tap the bot's face in a chat to get there"),
        ]),
        WhatsNewRelease(build: 103, items: [
            WhatsNewItem(symbol: "textformat.size", text: "A bolder look: every screen says one thing first"),
            WhatsNewItem(symbol: "waveform.path.ecg", text: "Status opens with the answer, then what needs a look"),
            WhatsNewItem(symbol: "circle.circle", text: "In Chats, a ring marks a bot that is working"),
            WhatsNewItem(symbol: "gauge.with.dots.needle.67percent", text: "A provider's page opens with its fullest limit"),
            .fix("Rows no longer show through the tab bar"),
            .fix("“All good” now needs a fresh report from your Mac"),
        ]),
        WhatsNewRelease(build: 100, items: [
            WhatsNewItem(symbol: "waveform", text: "Hands-free voice lets the Mac start on a reply while you pause"),
        ]),
        WhatsNewRelease(build: 99, items: [
            WhatsNewItem(symbol: "waveform", text: "Hands-free voice can send sooner when you finish a sentence"),
        ]),
        WhatsNewRelease(build: 98, items: [
            .fix("Reply audio no longer goes silent with the ringer off"),
            WhatsNewItem(symbol: "play.circle", text: "Reply clips show time and progress, or why they can't play"),
        ]),
        WhatsNewRelease(build: 97, items: [
            .fix("Background sound no longer lowers reply volume"),
            .fix("Spoken replies resume after audio route changes"),
            WhatsNewItem(symbol: "waveform", text: "Settings › Voice: compare echo cancellation offline"),
            WhatsNewItem(symbol: "headphones", text: "Bluetooth replies default to full-quality playback"),
        ]),
        WhatsNewRelease(build: 96, items: [
            WhatsNewItem(symbol: "waveform", text: "Voice mode waits longer, with Send now and Hold to talk"),
        ]),
        WhatsNewRelease(build: 95, items: [
            .fix("Spoken replies could play no sound"),
            .fix("Sound near the microphone no longer mutes a reply"),
            WhatsNewItem(symbol: "speaker.wave.2", text: "Settings › Voice: Play test sound"),
        ]),
        WhatsNewRelease(build: 94, items: [
            WhatsNewItem(symbol: "waveform", text: "Talk with Hermes hands-free right in the chat"),
            WhatsNewItem(symbol: "captions.bubble", text: "Replies are spoken with a caption; talk over them any time"),
            WhatsNewItem(symbol: "arrow.counterclockwise", text: "Repeat a reply, or mark one that sounded wrong"),
            WhatsNewItem(symbol: "textformat.abc", text: "Settings › Voice: voice, tone and your own words"),
        ]),
        WhatsNewRelease(build: 92, items: [
            WhatsNewItem(symbol: "hand.raised", text: "You approve each AI provider by name before chats go to it"),
            WhatsNewItem(symbol: "lock.doc", text: "Settings › Privacy lists allowed AI providers; withdraw any time"),
            .fix("Reopening chats and viewing photos uses less data"),
            .fix("An approval shows even while another sheet is open"),
            .fix("A stalled notification no longer freezes every chat"),
        ]),
        WhatsNewRelease(build: 91, items: [
            .fix("Notifications keep arriving after a brief network drop"),
            .fix("Context breakdowns stay with their own chat and gateway"),
            .fix("The model you picked stays picked after a reconnect"),
        ]),
        WhatsNewRelease(build: 90, items: [
            .fix("Chat holds still while Hermes thinks and the keyboard is up"),
        ]),
        WhatsNewRelease(build: 89, items: [
            WhatsNewItem(symbol: "chart.bar", text: "See what takes up space in each chat's context window"),
            .fix("Confirm model switches on your phone without losing a message"),
            WhatsNewItem(symbol: "arrow.triangle.2.circlepath", text: "Set a one-time cost limit for switching models in large chats"),
            WhatsNewItem(symbol: "bell.badge", text: "Receive encrypted notifications without your own Apple push key"),
        ]),
        WhatsNewRelease(build: 88, items: [
            WhatsNewItem(symbol: "battery.75percent", text: "See your computer's battery from the connection dot"),
        ]),
        WhatsNewRelease(build: 87, items: [
            .fix("Approvals appear while Thinking is open"),
            .fix("New replies stay visible after you tap the chat"),
            .fix("Reply alerts recover when delivery is interrupted"),
        ]),
        WhatsNewRelease(build: 86, items: [
            .fix("Thinking stays open while Hermes works"),
            .fix("Scroll up in Thinking without being pulled back down"),
        ]),
        WhatsNewRelease(build: 85, items: [
            .fix("Tap outside a search field or scroll to put the keyboard away"),
        ]),
        WhatsNewRelease(build: 84, items: [
            .fix("Chat stays put when a row above you changes height"),
            .fix("Replies you asked for always make a sound"),
            .fix("Chats recover faster while Hermes restarts"),
        ]),
        WhatsNewRelease(build: 83, items: [
            .fix("Keep control of scrolling while a reply streams"),
            .fix("Notifications skip empty check-ins"),
            .fix("A quick follow-up in the same chat arrives quietly"),
            WhatsNewItem(symbol: "chart.bar.xaxis", text: "Scroll diagnostics go only to your Mac. Turn off in Settings"),
        ]),
        WhatsNewRelease(build: 82, items: [
            .fix("Get separate alerts for replies, approvals, and questions"),
            .fix("Keep alerts visible when you leave a chat or switch tabs"),
        ]),
        WhatsNewRelease(build: 80, items: [
            .fix("Keep your place in chat history while a reply arrives"),
        ]),
        WhatsNewRelease(build: 79, items: [
            .fix("GIF playback controls sit beside the image when space allows"),
        ]),
        WhatsNewRelease(build: 78, items: [
            .fix("Animated GIFs play in chat and fullscreen"),
            .fix("Videos keep their place when you leave fullscreen"),
            .fix("Older replies can still open saved media"),
        ]),
        WhatsNewRelease(build: 77, items: [
            .fix("Notification replies keep previously queued messages"),
            .fix("Repeated skill actions show their own results"),
            WhatsNewItem(symbol: "arrow.triangle.2.circlepath", text: "See desktop chat activity while a phone reply is open"),
        ]),
        WhatsNewRelease(build: 76, items: [
            WhatsNewItem(symbol: "bell.badge", text: "Missed alerts still arrive after the Mac restarts"),
            .fix("Long, emoji-heavy replies no longer drop their notification"),
            .fix("Mothership's chat lists load every profile, every time"),
        ]),
        WhatsNewRelease(build: 75, items: [
            WhatsNewItem(symbol: "pm.spark", text: "Notifications when a reply finishes, even if the app was closed"),
            WhatsNewItem(symbol: "pm.shield-check", text: "Alerts for questions, approvals, failures and finished tasks"),
            WhatsNewItem(symbol: "pm.bot", text: "New icons for bots, projects, pins, archive and the Mac"),
        ]),
        WhatsNewRelease(build: 74, items: [
            WhatsNewItem(symbol: "tablecells", text: "Tables wrap long notes, with Copy right under them"),
            WhatsNewItem(symbol: "clock", text: "Swipe left for times without the chat jumping"),
            WhatsNewItem(symbol: "photo.on.rectangle", text: "New photos and videos hold still at the bottom"),
        ]),
        WhatsNewRelease(build: 73, items: [
            WhatsNewItem(symbol: "arrow.down.to.line", text: "Chats open on the newest message, drawn, every time"),
            WhatsNewItem(symbol: "square.and.arrow.up", text: "Share files, photos, links and text from any app into a chat"),
            WhatsNewItem(symbol: "icloud.and.arrow.up", text: "Big files keep uploading after you leave the app"),
            WhatsNewItem(symbol: "mic", text: "Record a voice message from the + menu"),
            WhatsNewItem(symbol: "doc.viewfinder", text: "Scan documents into a multi-page PDF"),
            WhatsNewItem(symbol: "folder", text: "Attach whole folders; they go up zipped"),
            WhatsNewItem(symbol: "hand.draw", text: "Drag files, photos, links or text onto a chat"),
            WhatsNewItem(symbol: "doc.on.clipboard", text: "Paste any copied file, video, PDF or photo"),
            WhatsNewItem(symbol: "icloud.and.arrow.down", text: "See iCloud download progress while attaching"),
            WhatsNewItem(symbol: "photo.stack", text: "Every iPhone photo, video and audio format sends as is"),
            WhatsNewItem(symbol: "square.stack.3d.up", text: "Bursts, Portrait depth and spatial video are described"),
            WhatsNewItem(symbol: "film", text: "Attachments show video frames and document pages"),
        ]),
        WhatsNewRelease(build: 72, items: [
            WhatsNewItem(symbol: "doc.on.clipboard", text: "Pasted text opens to read first, with Copy"),
            WhatsNewItem(symbol: "photo.on.rectangle", text: "Photos upload at full size, exactly as taken"),
            WhatsNewItem(symbol: "video", text: "Send any video or audio file; the agent watches it"),
            WhatsNewItem(symbol: "play.rectangle", text: "Videos and audio play right in the chat"),
            WhatsNewItem(symbol: "camera", text: "The camera records video, and Live Photos send whole"),
            WhatsNewItem(symbol: "plus.magnifyingglass", text: "Photos open full screen sharp, with pinch to zoom"),
            WhatsNewItem(symbol: "text.bubble", text: "Long messages show more, and open from the bubble"),
            WhatsNewItem(symbol: "fish", text: "The working line sits on the chat, above the message box"),
            .fix("Opening a huge paste no longer freezes the app"),
            .fix("Chats open on the newest message"),
        ]),
        WhatsNewRelease(build: 71, items: [
            WhatsNewItem(symbol: "fish", text: "Hermes's working indicator now sits above the message box"),
            .fix("Opening a chat lands on the last message"),
            .fix("The last lines stay clear of a queued message card"),
        ]),
        WhatsNewRelease(build: 70, items: [
            .fix("Unsent drafts survive signing out and back in"),
            .fix("Re-pairing with a new code keeps your drafts"),
            .fix("Drafts save while the phone is locked"),
            .fix("Edit as New Message keeps your old draft one Undo away"),
            WhatsNewItem(symbol: "externaldrive.badge.icloud", text: "Your Mac keeps a backup of each unsent draft"),
            WhatsNewItem(symbol: "tray.and.arrow.down", text: "Settings › Drafts: recover drafts from an earlier sign-in"),
        ]),
        WhatsNewRelease(build: 69, items: [
            WhatsNewItem(symbol: "fish", text: "The trout is silver now, with a pink band down its side"),
        ]),
        WhatsNewRelease(build: 68, items: [
            WhatsNewItem(symbol: "flame", text: "A new Prometheus mark: fire from the gods, held out to you"),
        ]),
        WhatsNewRelease(build: 67, items: [
            WhatsNewItem(symbol: "creditcard", text: "Subscription usage reads \"+ sub\", not \"plan\""),
        ]),
        WhatsNewRelease(build: 66, items: [
            WhatsNewItem(symbol: "flame", text: "The app is called Prometheus everywhere, sign-in to Settings"),
            WhatsNewItem(symbol: "sparkles.rectangle.stack", text: "Sample chats use neutral agent names"),
        ]),
        WhatsNewRelease(build: 65, items: [
            .fix("A queued message no longer shows twice when its turn starts"),
            .fix("The Mac's chat engine could freeze until restarted; fixed"),
            .fix("Messages with a document or video show your words, not a note"),
            .fix("A queued message is never swallowed as an answer to a question"),
            .fix("Closing the app mid-send no longer loses track of the message"),
            .fix("The chat list shows the model that actually replied last"),
            .fix("The Latest button works mid-scroll, not only once it stops"),
        ]),
        WhatsNewRelease(build: 64, items: [
            WhatsNewItem(symbol: "sparkles.rectangle.stack", text: "Explore a Sample: try the app with no Mac, nothing sent"),
            WhatsNewItem(symbol: "hand.raised", text: "A clear note on where your messages go before you sign in"),
            WhatsNewItem(symbol: "lock.doc", text: "Privacy Policy and Help links in Settings"),
        ]),
        WhatsNewRelease(build: 63, items: [
            WhatsNewItem(symbol: "fish", text: "Subagents get their own sprite: a rainbow trout by default"),
            WhatsNewItem(symbol: "list.bullet.indent", text: "Patch notes show new features and repairs in separate lists"),
            .fix("Chats open on their last message, never on blank space"),
            .fix("Bottom-of-chat math counted the header, stranding chats"),
            .fix("Typing in a very long draft no longer writes it all per key"),
            .fix("No flash when a chat opens"),
            .fix("A model switch made mid-reply sticks; queued ones can't undo it"),
            .fix("Orange warning only when a fallback model really answered"),
            .fix("Thinking line sits right above the message box"),
            .fix("One tight action row per turn instead of under every reply"),
            .fix("Crisper message bubbles: the glow stays outside the edge"),
        ]),
        WhatsNewRelease(build: 62, items: [
            .fix("A long draft no longer slows chats down or freezes them"),
            .fix("The full editor opens at once, however long the draft"),
            WhatsNewItem(symbol: "speedometer", text: "120 Hz scrolling on ProMotion iPhones"),
        ]),
        WhatsNewRelease(build: 61, items: [
            .fix("Long chats scroll at full speed: each message is laid out once"),
            .fix("The freezes and crashes from your hang reports"),
        ]),
        WhatsNewRelease(build: 60, items: [
            .fix("Long chats scroll smoothly again"),
            .fix("A freeze (and crash) in chats with very long messages"),
        ]),
        WhatsNewRelease(build: 59, items: [
            WhatsNewItem(symbol: "pm.shield-check", text: "Projects have Rules: hard do's and don'ts Hermes follows"),
            WhatsNewItem(symbol: "arrow.triangle.2.circlepath", text: "Projects keep growing as you come back to the same work"),
            WhatsNewItem(symbol: "bubble.left.and.text.bubble.right", text: "Projects tab: make a new project from any recent chat"),
            WhatsNewItem(symbol: "doc.text", text: "Hermes fills in Context.md, repo docs and the files you edited"),
        ]),
        WhatsNewRelease(build: 58, items: [
            WhatsNewItem(symbol: "clock", text: "Hold Send to schedule a message for later or at reset"),
            WhatsNewItem(symbol: "bubble.left.and.bubble.right", text: "Status: chat names, models, and each subagent’s parent"),
        ]),
        WhatsNewRelease(build: 57, items: [
            WhatsNewItem(symbol: "arrow.triangle.branch", text: "Branch from any message: hold it, then Branch from Here"),
            WhatsNewItem(symbol: "pm.puzzle", text: "Add-ons: browse and install skills, plugins and MCP servers"),
            WhatsNewItem(symbol: "pm.shield-check", text: "Hermes scans every skill before it installs; you approve"),
            .fix("Queued and guiding messages stay in the chat until sent"),
            .fix("A blip on the Mac no longer freezes a reply in progress"),
        ]),
        WhatsNewRelease(build: 56, items: [
            WhatsNewItem(symbol: "magnifyingglass", text: "Search inside any chat: whole history, jump between matches"),
            WhatsNewItem(symbol: "arrow.down.circle", text: "Latest button: small, see-through, only when you've scrolled up"),
            WhatsNewItem(symbol: "text.line.first.and.arrowtriangle.forward", text: "Thinking line is one clean line; the sprite keeps its size"),
            .fix("A message moved from the queue to guide is never lost"),
            WhatsNewItem(symbol: "book.closed", text: "Skill edits show what changed in the tool cards"),
        ]),
        WhatsNewRelease(build: 55, items: [
            WhatsNewItem(symbol: "photo.on.rectangle", text: "Your photos stay in the message you sent, with upload progress"),
            WhatsNewItem(symbol: "square.stack.3d.up", text: "Over 10 photos go as messages of 10, so Hermes sees every one"),
            WhatsNewItem(symbol: "externaldrive.badge.checkmark", text: "Photos past 10 and originals are kept on the Mac, not deleted"),
        ]),
        WhatsNewRelease(build: 54, items: [
            WhatsNewItem(symbol: "pm.folder-plus", text: "Make any chat a project in one tap"),
            WhatsNewItem(symbol: "pm.spark", text: "Hermes drafts projects for topics you keep coming back to"),
            WhatsNewItem(symbol: "checkmark.circle", text: "Keep or dismiss a project Hermes made; dismissed stays dismissed"),
            WhatsNewItem(symbol: "pm.spark", text: "Silver is brushed metal that catches the light as you tilt"),
        ]),
        WhatsNewRelease(build: 52, items: [
            WhatsNewItem(symbol: "pm.spark", text: "Silver is real metal now, measured from a silk print"),
            WhatsNewItem(symbol: "light.max", text: "The glow is visible on black: a core plus a wide bloom"),
        ]),
        WhatsNewRelease(build: 51, items: [
            WhatsNewItem(symbol: "person.badge.shield.checkmark", text: "A busy Mac no longer signs you out"),
            WhatsNewItem(symbol: "photo.stack", text: "Big photo batches send; camera photos go full size"),
            WhatsNewItem(symbol: "doc.zipper", text: "Keynote, Pages, Numbers and iCloud files attach"),
            WhatsNewItem(symbol: "doc.on.clipboard", text: "Paste a copied PDF or file to attach it"),
            WhatsNewItem(symbol: "exclamationmark.bubble", text: "Errors say what happened, not a code"),
        ]),
        WhatsNewRelease(build: 50, items: [
            WhatsNewItem(symbol: "pm.spark", text: "Sprites: a salmon, a macaw, and optional kawaii faces"),
        ]),
        WhatsNewRelease(build: 49, items: [
            WhatsNewItem(symbol: "pm.spark", text: "Silver accent and a brighter, wider glow in Dark"),
        ]),
        WhatsNewRelease(build: 48, items: [
            WhatsNewItem(symbol: "photo.stack", text: "Send 15+ photos at once; past 10 they go by path"),
            WhatsNewItem(symbol: "doc", text: "Any file type; iPhone photos arrive as HEIC, full size"),
            WhatsNewItem(symbol: "exclamationmark.bubble", text: "Says how many photos couldn't load, not just one"),
        ]),
        WhatsNewRelease(build: 44, items: [
            WhatsNewItem(symbol: "moon.stars", text: "Thermocline Dark gains deeper blues and a soft glow"),
            WhatsNewItem(symbol: "circle.grid.2x2", text: "Colored bot discs and badges are easier to tell apart"),
            WhatsNewItem(symbol: "bell.badge", text: "More reliable reply alerts when your iPhone sleeps"),
        ]),
        WhatsNewRelease(build: 43, items: [
            WhatsNewItem(symbol: "list.bullet.rectangle", text: "What's new is a real changelog, shown once per build"),
            WhatsNewItem(symbol: "circle.hexagongrid", text: "The colorful orb is back: Appearance › Sprites › Color orb"),
            WhatsNewItem(symbol: "bell.slash", text: "\"Still working\" shows once per reply, silently"),
        ]),
        WhatsNewRelease(build: 42, items: [
            WhatsNewItem(symbol: "exclamationmark.triangle", text: "Header says when a fallback model answered"),
            WhatsNewItem(symbol: "arrow.triangle.branch", text: "See each bot's fallback models, tagged Plan, Free or Paid"),
            WhatsNewItem(symbol: "clock", text: "Model sheet shows who wrote the last reply, and when"),
        ]),
        WhatsNewRelease(build: 41, items: [
            WhatsNewItem(symbol: "text.quote", text: "Reply to several messages in one"),
            WhatsNewItem(symbol: "dollarsign.circle", text: "Cost per model: paid vs covered by your plan"),
            WhatsNewItem(symbol: "circle.grid.2x2", text: "Bot icons in each bot's own color"),
            WhatsNewItem(symbol: "bell.badge", text: "Notifications for other chats while the app is open"),
            WhatsNewItem(symbol: "arrowshape.turn.up.left", text: "Reply straight from a notification"),
        ]),
        WhatsNewRelease(build: 40, items: [
            WhatsNewItem(symbol: "arrow.clockwise", text: "Retry a failed reply when limits reset"),
            WhatsNewItem(symbol: "pm.spark", text: "Playful thinking lines; tap to read the thinking"),
            WhatsNewItem(symbol: "stopwatch", text: "Timestamps on every tool step"),
            WhatsNewItem(symbol: "moon", text: "Ash dark canvas for Thermocline"),
        ]),
        WhatsNewRelease(build: 39, items: [
            WhatsNewItem(symbol: "photo.on.rectangle", text: "Images show where Hermes mentions them"),
            WhatsNewItem(symbol: "text.cursor", text: "Select text across a whole reply"),
            WhatsNewItem(symbol: "pm.bots", text: "Tap a subagent to see what it's doing"),
            WhatsNewItem(symbol: "arrow.uturn.backward", text: "Take a message back, images included"),
            WhatsNewItem(symbol: "hand.point.left", text: "Edge swipe goes back, always"),
        ]),
    ]

    static var currentBuild: Int {
        Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    }

    /// The newest list this build has (a build with no list of its own shows the one before).
    private static func release(forBuild build: Int, in releases: [WhatsNewRelease]) -> WhatsNewRelease? {
        releases.filter { $0.build <= build }.max { $0.build < $1.build }
    }

    static func newest(forBuild build: Int, in releases: [WhatsNewRelease] = releases) -> Int {
        release(forBuild: build, in: releases)?.build ?? 0
    }

    /// Marks seen here, not at dismiss, so returning to Chats can't reopen it.
    static func takeDue(build: Int = currentBuild, defaults: UserDefaults = .standard) -> Bool {
        // Screenshot runs (`-HMNoWhatsNew 1`) never show it, so a capture shows the screen asked for.
        if defaults.bool(forKey: "HMNoWhatsNew") { return false }
        guard let release = release(forBuild: build, in: releases) else { return false }
        return takeDue(release, defaults: defaults)
    }

    static func takeDue(_ release: WhatsNewRelease, defaults: UserDefaults) -> Bool {
        let seen = defaults.object(forKey: seenKey) as? Int
        if let seen, seen > release.build { return false }
        let fingerprint = release.fingerprint
        if seen == release.build {
            let previous = defaults.string(forKey: fingerprintKey)
            guard fingerprint != previous else { return false }
            defaults.set(fingerprint, forKey: fingerprintKey)
            // A build already seen before fingerprints were stored stays caught up.
            return previous != nil
        }
        defaults.set(release.build, forKey: seenKey)
        defaults.set(fingerprint, forKey: fingerprintKey)
        // A fresh install starts caught up. Signed-in users upgrading from earlier releases get one look.
        return seen != nil || defaults.string(forKey: "server") != nil
    }
}
