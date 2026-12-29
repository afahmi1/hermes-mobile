import SwiftUI

/// The Mac's status dashboard, native: what's running, bots, cron jobs, incidents, providers, what's new.
/// Everything is discovered on the Mac on every refresh, so new bots and cron jobs appear on their own.
struct StatusView: View {
    @Environment(AppModel.self) private var app
    @State private var path = NavigationPath()
    @State private var jobFilter: JobFilter = .all
    @State private var showAllJobs = false
    @State private var expanded: Set<String> = []
    @State private var gatewayOpen: Bool?
    @State private var tokensOpen = false
    @AppStorage(StatusPulse.key) private var pulse = true
    @State private var restartAllowed = false
    @Environment(\.dynamicTypeSize) private var typeSize
    /// Read so the statement is worked out again when the app comes back: an old page must not say "All good."
    @Environment(\.scenePhase) private var scenePhase
    #if DEBUG
    // Screenshot QA (debug builds only): `-HMOpenProvider anthropic` opens that provider's usage screen.
    @State private var debugProvider = UserDefaults.standard.string(forKey: "HMOpenProvider")
    #endif

    private var status: StatusModel { app.status }
    private var p: JV? { status.payload }

    enum JobFilter: String, CaseIterable, Identifiable {
        case active = "Active", paused = "Paused", failing = "Failing", all = "All"
        var id: String { rawValue }
    }

    init() {
        #if DEBUG
        // Screenshot QA (debug builds only): `-HMStatusShowAllJobs YES` starts with the full job list open.
        _showAllJobs = State(initialValue: UserDefaults.standard.bool(forKey: "HMStatusShowAllJobs"))
        #endif
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollViewReader { proxy in
            List {
                if HMTheme.isThermocline, let p {
                    // The answer, what needs a look, what is running, then the numbers and the rest.
                    summary(p)
                    running(p)
                    numbers(p)
                    jobs(p)
                    changes(p)
                    recent(p)
                    gateway(p)
                    ProviderUsageSection()
                    tokens(p)
                } else if let p {
                    attention(p)
                    summary(p)
                    running(p)
                    changes(p)
                    jobs(p)
                    incidents(p)
                    recent(p)
                    gateway(p)
                    ProviderUsageSection()
                    tokens(p)
                } else { attention(nil) }
                if p == nil, status.error == nil {
                    HMLoadingRows(label: "Loading status", rows: 3, disc: false)
                        .listRowInsets(EdgeInsets()).listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
                // Outside the payload: a stuck or crashed Hermes is exactly when the status dashboard is gone.
                if restartAllowed { RestartSection() }
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(.compact)
            .contentMargins(.top, HMTheme.isThermocline ? 0 : nil, for: .scrollContent)
            .hmCanvas(tabEdge: .always)
            .task { restartAllowed = (try? await API.shared.capabilities())?.restartable ?? false }
            #if DEBUG
            .task(id: p != nil) {
                // `-HMStatusScrollJobs YES` scrolls the cron jobs section to the top for screenshots.
                guard p != nil, UserDefaults.standard.bool(forKey: "HMStatusScrollJobs") else { return }
                try? await Task.sleep(for: .seconds(1))
                if UserDefaults.standard.bool(forKey: "HMStatusScrollEnd") { proxy.scrollTo("jobsEnd", anchor: .bottom) }
                else { proxy.scrollTo("jobs", anchor: UnitPoint(x: 0.5, y: -0.1)) }
            }
            #endif
            .navigationTitle("Status")
            // The state is this page's headline; its name is already in the bar and the tab.
            .navigationBarTitleDisplayMode(HMTheme.isThermocline ? .inline : .automatic)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { ConnectionBadge(pill: true) }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { Task { await refreshNow() } } label: {
                        Group {
                            if status.refreshingProviders { ProgressView() }
                            else { Image(systemName: "arrow.clockwise") }
                        }
                        .hmTouchTarget()
                    }
                    .disabled(status.refreshingProviders)
                    .accessibilityLabel("Refresh status")
                }
            }
            .refreshable { await status.refresh(app: app) }
            .navigationDestination(for: ChatRef.self) { ChatView(ref: $0) }
            .navigationDestination(for: Bot.self) { BotDetailView(bot: $0) }
            #if DEBUG
            .navigationDestination(isPresented: Binding(get: { debugProvider != nil && p != nil },
                                                        set: { if !$0 { debugProvider = nil } })) {
                ProviderUsageSection.debugDetail(debugProvider ?? "")
            }
            #endif
            .onAppear {
                status.visible = true
                status.markSeen()
                Task { await status.refresh(app: app) }
            }
            .onDisappear { status.visible = false }
            .onChange(of: status.newestEventAt) { _, _ in if status.visible { status.markSeen() } }
            }
        }
    }

    // MARK: attention and overview

    private func refreshNow() async {
        status.refreshingProviders = true
        await status.refresh(force: true, app: app)
        status.refreshingProviders = false
    }

    private func isFailing(_ job: JV) -> Bool { StatusJobs.isFailing(job) }

    /// The one "Show all N" / "Show fewer" row every capped list ends with.
    private func moreRow(_ key: String, total: Int, open: Bool) -> some View {
        Button {
            withAnimation(HMMotion.standard) { if open { expanded.remove(key) } else { expanded.insert(key) } }
        } label: {
            HStack {
                Text(open ? "Show fewer" : "Show all \(total)")
                Spacer(minLength: HMDesign.small)
                Image(systemName: open ? "chevron.up" : "chevron.down").imageScale(.small).accessibilityHidden(true)
            }
            .font(.subheadline)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tint)
        .accessibilityHint(open ? "Collapses the list" : "Expands the list")
    }

    /// The first `limit` rows, and a Show all / Show fewer row when there are more.
    @ViewBuilder private func capped<Row: View>(_ key: String, _ items: [JV], limit: Int,
                                                @ViewBuilder row: @escaping (JV) -> Row) -> some View {
        let open = expanded.contains(key)
        let shown = open ? items : Array(items.prefix(limit))
        ForEach(Array(shown.enumerated()), id: \.offset) { _, item in row(item) }
        if items.count > limit { moreRow(key, total: items.count, open: open) }
    }

    /// What needs a decision first: a failed refresh, emergency stop, gateway reasons. Freshness comes with it.
    private func hasAttention(_ p: JV) -> Bool {
        status.error != nil || !p["gateway"]["estop"].array.isEmpty || !p["gateway"]["reasons"].array.compactMap(\.string).isEmpty
    }

    @ViewBuilder private func attention(_ p: JV?) -> some View {
        let stop = p?["gateway"]["estop"].array.isEmpty == false
        let reasons = (p?["gateway"]["reasons"].array ?? []).compactMap(\.string)
        if status.error != nil || stop || !reasons.isEmpty {
            Section(header: HMHeader("Needs attention")) {
                if let e = status.error {
                    VStack(alignment: .leading, spacing: HMDesign.small) {
                        Label(e, icon: .macOff)
                        if p != nil { Text("Showing the last update.").font(HMDesign.metadata).foregroundStyle(HMDesign.text2) }
                        Button("Try again") { Task { await refreshNow() } }
                            .disabled(status.refreshingProviders)
                            .hmTouchTarget()
                    }
                }
                if stop {
                    Label {
                        Text("Emergency stop is on. Cron and new gateway turns are paused. Run `hermes resume` on the server.")
                    } icon: {
                        Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(HMDesign.danger)
                    }
                }
                ForEach(Array(reasons.enumerated()), id: \.offset) { _, text in
                    Label(text, systemImage: "exclamationmark.triangle.fill")
                }
            }.hmRows()
        }
    }

    /// Thermocline's statement: a few fixed words, never a name, with one plain line above them.
    private struct Statement {
        var words: String
        var line: String
        var tone: Color
        /// The page below is not what the Mac says now.
        var old = false
    }

    /// The words follow the live check first, then the age of the page, then what the page says. "All good." is last:
    /// it needs a fresh, healthy report from a Mac that answers and accepts this phone.
    private func statement(_ p: JV, name: String, trouble: [String], running: Int, now: Date = .now) -> Statement {
        _ = scenePhase
        let health = (p["gateway"]["health"].string ?? "unknown").lowercased()
        let phase = (app.health?.phase ?? p["gateway"]["state"].string ?? "").lowercased()
        func at(_ date: Date?) -> String? {
            date.map { Calendar.current.isDateInToday($0) ? $0.formatted(date: .omitted, time: .shortened) : $0.formatted(date: .abbreviated, time: .shortened) }
        }
        let page = at(status.updatedAt).map { "Last update at \($0)" } ?? "No update yet"
        if app.needsLogin { return Statement(words: "Sign in again.", line: "\(name) did not accept this phone's sign-in", tone: HMDesign.caution, old: true) }
        if app.healthFailure != nil {
            return Statement(words: "No answer.", line: at([app.lastHealthCheck, status.updatedAt].compactMap { $0 }.max()).map { "\(name) last answered at \($0)" } ?? "\(name) has not answered yet",
                             tone: HMDesign.danger, old: true)
        }
        if status.error != nil { return Statement(words: "Out of date.", line: page, tone: HMDesign.caution, old: true) }
        if phase == "draining" { return Statement(words: "Finishing.", line: "\(name) finishes current replies, then restarts", tone: HMDesign.caution) }
        if ["starting", "restarting", "stopping", "waiting"].contains(phase) { return Statement(words: "Restarting.", line: "\(name) is not ready yet", tone: HMDesign.caution) }
        if health == "down" || ["stopped", "unavailable"].contains(phase) || app.health?.ok == false {
            return Statement(words: "Down.", line: "Hermes is not answering on \(name)", tone: HMDesign.danger)
        }
        // The page refreshes every 30 s or faster. Older than this means the app was away and has not caught up.
        let age = status.updatedAt.map { now.timeIntervalSince($0) } ?? .infinity
        if age > 90 { return Statement(words: "Checking.", line: page, tone: HMDesign.text3, old: true) }
        if !trouble.isEmpty { return Statement(words: "Needs a look.", line: trouble.joined(separator: ", "), tone: HMDesign.caution) }
        if health == "degraded" { return Statement(words: "Needs a look.", line: "\(name) is only partly working", tone: HMDesign.caution) }
        guard health == "healthy" else { return Statement(words: "Not sure.", line: "\(name) did not report its health", tone: HMDesign.text3) }
        // The report's own age, plus how long it has been on this phone.
        let heard = p["gateway"]["heartbeat_age_s"].double.map { max(0, Int(($0 + max(0, age)).rounded())) }
            .map { $0 <= 2 ? "heard just now" : $0 < 120 ? "heard \($0)s ago" : "last heard \($0 / 60) min ago" }
        return Statement(words: running > 0 ? "Working." : "All good.", line: [name, heard].compactMap { $0 }.joined(separator: ", "), tone: HMDesign.success)
    }

    /// One statement for how everything is, then only the numbers that say something. Zeros stay out.
    @ViewBuilder private func summary(_ p: JV) -> some View {
        let g = p["gateway"], J = p["jobs"]
        let failing = J["jobs"].array.filter(isFailing).count
        let incidents = J["incidents"].array.count
        let name = API.shared.baseURL.map(SavedGateways.displayName) ?? "Your Mac"
        let running = p["agents"].array.count
        let trouble = [failing > 0 ? "\(failing) failing job\(failing == 1 ? "" : "s")" : nil,
                       incidents > 0 ? "\(incidents) incident\(incidents == 1 ? "" : "s")" : nil].compactMap { $0 }
        if HMTheme.isThermocline {
            let now = statement(p, name: name, trouble: trouble, running: running)
            Section {
                hero(words: now.words, tone: now.tone, line: now.line)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
            }
            attention(p)
            // Straight under "Needs a look." it needs no title of its own. With anything else in between, it does.
            self.trouble(p, header: now.words == "Needs a look." && !hasAttention(p) ? nil : now.old ? "Needed a look at the last update" : "Needs a look")
        } else {
            let health = (g["health"].string ?? "unknown").lowercased()
            let phase = (app.health?.phase ?? g["state"].string ?? "").lowercased()
            let heard = g["heartbeat_age_s"].double.map { max(0, Int($0.rounded())) }
            let (headline, tone): (String, Color) = {
                if health == "down" || phase == "stopped" { return ("\(name) is down", HMDesign.danger) }
                if phase == "draining" { return ("Finishing current replies, then restarting", HMDesign.caution) }
                if ["starting", "restarting"].contains(phase) { return ("\(name) is restarting", HMDesign.caution) }
                if failing > 0 || incidents > 0 || health == "degraded" { return ("\(name) needs a look", HMDesign.caution) }
                return (running > 0 ? "\(name) is working" : "All good on \(name)", HMDesign.success)
            }()
            // What needs a look comes first: the headline promises it, so the line opens with it.
            let detail = trouble + [running > 0 ? (running == 1 ? "1 reply running" : "\(running) replies running") : "Idle",
                                    heard.map { $0 <= 2 ? "heard just now" : $0 < 120 ? "heard \($0)s ago" : "last heard \($0 / 60) min ago" },
                                    "\(p["bots"].array.count) bots"].compactMap { $0 }
            let (active, tokens) = counts(p)
            Section {
                classicOverview(headline, tone: tone, detail: detail)
                if pulse { HeartbeatStrip(beats: app.beats) }
                figures([active > 0 ? ("Scheduled", "\(active)") : nil,
                         tokens > 0 ? ("Cron tokens 24h", Self.compact(tokens)) : nil].compactMap { $0 })
            }
            .hmRows()
        }
    }

    /// Jobs that are on, and what scheduled jobs used in a day.
    private func counts(_ p: JV) -> (active: Int, tokens: Int) {
        (p["jobs"]["jobs"].array.filter { !$0["paused"].bool }.count,
         p["jobs"]["tokens_24h"].array.reduce(0) { $0 + ($1["prompt"].int ?? 0) + ($1["completion"].int ?? 0) })
    }

    /// Thermocline: the numbers and the connection strip stand on the canvas under the lists they sum up.
    @ViewBuilder private func numbers(_ p: JV) -> some View {
        let (active, tokens) = counts(p)
        let stats = [active > 0 ? ("Scheduled jobs", "\(active)") : nil,
                     tokens > 0 ? ("Cron tokens, last 24h", Self.compact(tokens)) : nil].compactMap { $0 }
        if pulse || !stats.isEmpty {
            Section {
                figures(stats)
                if pulse { HeartbeatStrip(beats: app.beats) }
            }
            .listRowBackground(Color.clear).listRowSeparator(.hidden)
        }
    }

    /// Thermocline: everything behind "Needs a look.", directly under it. A failing job and an incident can be the same
    /// problem, but the Mac does not say so, and hiding one on a guess could hide a real one: both are listed.
    /// It has a header only when the statement says something else.
    @ViewBuilder private func trouble(_ p: JV, header: String?) -> some View {
        let failing = StatusJobs.ranked(p["jobs"]["jobs"].array.filter(isFailing))
        let open = p["jobs"]["incidents"].array
        if !failing.isEmpty || !open.isEmpty {
            Section {
                capped("failing", failing, limit: 3) { JobRow(job: $0, botName: app.botName($0["profile"].string ?? ""), showReason: false) }
                capped("incidents", open, limit: 3) { incidentRow($0) }
            } header: { if let header { HMHeader(header) } }.hmRows()
        }
    }

    /// The page's one loud line, on the bare canvas: a state dot and a plain sentence, then the state itself.
    private func hero(words: String, tone: Color, line: String) -> some View {
        VStack(alignment: .leading, spacing: HMDesign.small) {
            HStack(alignment: typeSize.isAccessibilitySize ? .firstTextBaseline : .center, spacing: 10) {
                Circle().fill(tone).frame(width: 11, height: 11).accessibilityHidden(true)
                Text(line).font(.subheadline.weight(.semibold)).foregroundStyle(HMDesign.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(words).hmStatement(40, lines: typeSize.isAccessibilitySize && words.contains(" ") ? 2 : 1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // The list clips each row to its section's rounded corner; without this the corner cut the dot.
        .padding(.top, HMDesign.section).padding(.bottom, HMDesign.small)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(words) \(line)")
        .accessibilityAddTraits(.isHeader)
    }

    /// Large numbers with their labels under them. Side by side, stacked at accessibility sizes in Thermocline.
    @ViewBuilder private func figures(_ stats: [(String, String)]) -> some View {
        if !stats.isEmpty {
            let loud = HMTheme.isThermocline
            let layout = loud && typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: HMDesign.medium))
                // Top-aligned: a caption that wraps at large text must not push its neighbor's number down.
                : AnyLayout(HStackLayout(alignment: .top, spacing: 0))
            layout {
                ForEach(stats, id: \.0) { s in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(s.1).font(loud ? HMDisplay.font(28, relativeTo: .title).monospacedDigit() : HMDesign.number(.title3, weight: .semibold))
                            .foregroundStyle(HMDesign.ink).lineLimit(loud ? 1 : nil).minimumScaleFactor(loud ? 0.6 : 1)
                        Text(s.0).font(.caption).foregroundStyle(HMDesign.text2).lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(OneSpokenFigure(on: loud))
                }
            }
            .padding(.vertical, loud ? HMDesign.micro : 0)
        }
    }

    private func classicOverview(_ headline: String, tone: Color, detail: [String]) -> some View {
        // At accessibility sizes the 44 pt disc took a third of the width beside a wrapping headline; the mark
        // shrinks to a dot on the headline's first line so the words get the full row.
        let large = typeSize.isAccessibilitySize
        return HStack(alignment: large ? .firstTextBaseline : .center, spacing: large ? HMDesign.small : 14) {
            ZStack {
                if !large { Circle().fill(tone.opacity(0.16)).frame(width: 44, height: 44) }
                Circle().fill(tone).frame(width: 12, height: 12)
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(headline).font(.headline)
                Text(detail.joined(separator: " · ")).font(.subheadline).foregroundStyle(HMDesign.text2)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    // MARK: sections

    /// One kind of header for the whole page. Some sections used to carry a dotted line and some did not.
    private func sectionHeading(_ title: String) -> some View { HMHeader(title) }

    @ViewBuilder private func running(_ p: JV) -> some View {
        let agents = p["agents"].array
        if !agents.isEmpty {
            Section(header: sectionHeading("Running now")) {
                capped("running", agents, limit: 5) { a in
                    let row = AgentRow(agent: a, botName: app.botName(a["profile"].string ?? ""))
                    if let sid = a["session_id"].string, let prof = a["profile"].string, a["kind"].string != "cron",
                       app.bot(prof)?.reachable == true {
                        NavigationLink(value: ChatRef(profile: prof, sessionId: sid)) { row }
                    } else {
                        row
                    }
                }
            }.hmRows()
        }
    }

    @ViewBuilder private func changes(_ p: JV) -> some View {
        let events = Array(p["changes"]["events"].array.prefix(8))
        if !events.isEmpty {
            Section(header: HMHeader("What's new")) {
                capped("changes", events, limit: 3) { e in
                    let change = e["type"].string == "removed" ? "Removed" : e["type"].string == "renamed" ? "Renamed" : "Added"
                    HStack(alignment: .firstTextBaseline, spacing: HMDesign.medium) {
                        // Thermocline: the line below already says Added, Renamed or Removed.
                        if !HMTheme.isThermocline {
                            Image(systemName: ["removed": "minus.circle.fill", "renamed": "pencil.circle.fill"][e["type"].string ?? ""] ?? "plus.circle.fill")
                                .foregroundStyle(e["type"].string == "removed" ? HMDesign.text2 : e["type"].string == "renamed" ? HMDesign.link : HMDesign.success)
                                .accessibilityHidden(true)
                        }
                        VStack(alignment: .leading, spacing: HMDesign.micro) {
                            Text(e["name"].string ?? "Unnamed").font(HMDesign.rowTitle).foregroundStyle(HMDesign.ink).lineLimit(1)
                            (Text([change, e["kind"].string?.capitalized, e["kind"].string == "bot" ? nil : app.botName(e["profile"].string ?? ""),
                                   e["old_name"].string.map { "was \($0)" }]
                                .compactMap { $0 }.joined(separator: " · ")) + RelTime.suffix(e["at"].date))
                                .font(HMDesign.data).foregroundStyle(HMDesign.text2).lineLimit(1)
                        }
                    }
                }
            }.hmRows()
        }
    }

    @ViewBuilder private func jobs(_ p: JV) -> some View {
        let all = p["jobs"]["jobs"].array
        // Failing jobs already stand at the top of the page in Thermocline; "All jobs" still lists every one.
        let top = StatusJobs.top(HMTheme.isThermocline ? all.filter { !isFailing($0) } : all)
        let ranked = StatusJobs.ranked(all)
        let filtered = ranked.filter { j in
            switch jobFilter {
            case .all: return true
            case .active: return !j["paused"].bool
            case .paused: return j["paused"].bool
            case .failing: return isFailing(j)
            }
        }
        if !all.isEmpty {
        Section {
            if showAllJobs {
                if typeSize.isAccessibilitySize {
                    Picker("Show", selection: $jobFilter) { ForEach(JobFilter.allCases) { Text($0.rawValue).tag($0) } }
                        .pickerStyle(.menu)
                } else {
                    Picker("Show", selection: $jobFilter) { ForEach(JobFilter.allCases) { Text($0.rawValue).tag($0) } }
                        .pickerStyle(.segmented)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
                }
                if filtered.isEmpty {
                    Text("No \(jobFilter.rawValue.lowercased()) jobs. Try another filter.").foregroundStyle(HMDesign.text2)
                }
                ForEach(Array(filtered.enumerated()), id: \.offset) { _, j in
                    JobRow(job: j, botName: app.botName(j["profile"].string ?? ""), showReason: true)
                }
            } else {
                if all.isEmpty { Text("No cron jobs are set up on this Mac.").foregroundStyle(HMDesign.text2) }
                ForEach(Array(top.enumerated()), id: \.offset) { _, j in
                    JobRow(job: j, botName: app.botName(j["profile"].string ?? ""), showReason: false)
                }
            }
            if all.count > StatusJobs.defaultLimit || (HMTheme.isThermocline && top.count < all.count) {
                Button {
                    withAnimation(HMMotion.standard) { showAllJobs.toggle(); jobFilter = .all }
                } label: {
                    HStack {
                        Text(showAllJobs ? "Show fewer" : "All jobs · \(all.count)")
                        Spacer(minLength: HMDesign.small)
                        Image(systemName: showAllJobs ? "chevron.up" : "chevron.down").imageScale(.small).accessibilityHidden(true)
                    }
                    .font(.subheadline)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .accessibilityHint(showAllJobs ? "Collapses the job list" : "Shows every cron job")
                .id("jobsEnd")
            }
        } header: { HMHeader("Scheduled jobs · \(all.filter { !$0["paused"].bool }.count) on").id("jobs") }.hmRows()
        }
    }

    @ViewBuilder private func incidents(_ p: JV) -> some View {
        let inc = p["jobs"]["incidents"].array
        if !inc.isEmpty {
            Section(header: sectionHeading("Open incidents")) {
                capped("incidents", inc, limit: 5) { incidentRow($0) }
            }.hmRows()
        }
    }

    private func incidentRow(_ i: JV) -> some View {
                    VStack(alignment: .leading, spacing: HMDesign.micro) {
                        AdaptiveTitleRow {
                            Text(i["name"].string ?? "Unnamed incident").font(HMDesign.rowTitle).foregroundStyle(HMDesign.ink)
                        } trailing: {
                            StatusPill(text: i["state"].string)
                        }
                        Text([app.botName(i["profile"].string ?? ""), i["failure_type"].string].compactMap { $0 }.joined(separator: " · "))
                            .font(HMDesign.data).foregroundStyle(HMDesign.text2)
                        if let err = i["error"].string {
                            Label(err, systemImage: "exclamationmark.triangle.fill").font(HMDesign.metadata).hmProblem().lineLimit(3)
                        }
                    }
    }

    @ViewBuilder private func recent(_ p: JV) -> some View {
        let rec = Array(p["jobs"]["recent"].array.prefix(10))
        if !rec.isEmpty {
            Section(header: HMHeader("Recent runs")) {
                capped("recent", rec, limit: 5) { r in
                    VStack(alignment: .leading, spacing: HMDesign.micro) {
                        HStack(spacing: HMDesign.small) {
                            Text(r["name"].string ?? "Unnamed run").font(HMDesign.rowTitle).foregroundStyle(HMDesign.ink).lineLimit(1)
                            Spacer(minLength: HMDesign.small)
                            StatusMark(text: r["status"].string)
                        }
                        (Text(app.botName(r["profile"].string ?? "")) + RelTime.suffix(r["claimed_at"].date))
                            .font(HMDesign.data).foregroundStyle(HMDesign.text2).lineLimit(1)
                        if ["failed", "error"].contains(r["status"].string ?? ""), let err = r["error"].string {
                            Label(err, systemImage: "exclamationmark.triangle.fill").font(HMDesign.metadata).hmProblem().lineLimit(2)
                        }
                    }
                }
            }.hmRows()
        }
    }

    /// Problems stay visible; the runtime facts and healthy platforms sit in one collapsed group.
    @ViewBuilder private func gateway(_ p: JV) -> some View {
        let g = p["gateway"]
        let platforms = g["platforms"].array
        let troubled = platforms.filter { $0["needs_attention"].bool || $0["error"].string != nil }
        let healthy = platforms.filter { !($0["needs_attention"].bool || $0["error"].string != nil) }
        let state = g["state"].string ?? "unknown"
        let problem = !["ok", "running", "healthy", "connected"].contains(state)
        Section(header: sectionHeading("Gateway")) {
            ForEach(Array(troubled.enumerated()), id: \.offset) { _, pl in platformRow(pl) }
            DisclosureGroup("Gateway details", isExpanded: Binding(get: { gatewayOpen ?? problem }, set: { gatewayOpen = $0 })) {
                LabeledContent("State") { StatusPill(text: g["state"].string) }
                if let started = g["started_at"].date { LabeledContent("Up since") { RelTime(date: started) } }
                if let store = g["session_store"].string { LabeledContent("Session store") { StatusPill(text: store) } }
                if let provider = p["providers"]["default_provider"].string {
                    LabeledContent("Provider", value: ProviderUsageSection.displayName(provider))
                }
                if let v = g["version"].string {
                    LabeledContent("Version") {
                        HStack(spacing: 4) {
                            Text("v\(v)")
                            if let sha = g["sha"].string { Text(sha).font(HMDesign.data).foregroundStyle(HMDesign.text2) }
                        }
                    }
                }
                ForEach(Array(healthy.enumerated()), id: \.offset) { _, pl in platformRow(pl) }
            }
        }.hmRows()
    }

    private func platformRow(_ pl: JV) -> some View {
        VStack(alignment: .leading, spacing: HMDesign.micro) {
            HStack(spacing: HMDesign.small) {
                Text(pl["name"].string ?? "Platform").lineLimit(1)
                Spacer(minLength: HMDesign.small)
                HStack(spacing: HMDesign.micro) {
                    if pl["needs_attention"].bool {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(HMDesign.caution).imageScale(.small)
                            .accessibilityLabel("Needs attention")
                    }
                    StatusMark(text: pl["state"].string)
                }
            }
            if let err = pl["error"].string {
                Label(err, systemImage: "exclamationmark.triangle.fill").font(HMDesign.metadata).hmProblem().lineLimit(3)
            }
        }
    }

    @ViewBuilder private func tokens(_ p: JV) -> some View {
        let t = p["jobs"]["tokens_24h"].array
        if !t.isEmpty {
            Section {
                DisclosureGroup("Cron tokens · 24h", isExpanded: $tokensOpen) {
                    ForEach(Array(t.enumerated()), id: \.offset) { _, row in
                        LabeledContent {
                            Text("\(row["runs"].int ?? 0) runs · \(Self.compact((row["prompt"].int ?? 0) + (row["completion"].int ?? 0)))").monospacedDigit()
                        } label: {
                            Text(row["model"].string ?? "Unknown model").font(.system(.subheadline, design: .monospaced)).lineLimit(2)
                        }
                    }
                }
            }.hmRows()
        }
    }

    static func compact(_ n: Int) -> String {
        n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1e6) : n >= 1000 ? String(format: "%.1fk", Double(n) / 1e3) : "\(n)"
    }
}

// MARK: - Rows

/// A number and its caption read as one element in Thermocline. Classic keeps two, as it was.
private struct OneSpokenFigure: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if on { content.accessibilityElement(children: .combine) } else { content }
    }
}

/// Page-local: success states collapse to a small green check; everything else keeps the pill.
struct StatusMark: View {
    let text: String?
    var body: some View {
        if let t = text, ["ok", "completed", "delivered", "connected", "healthy"].contains(t) {
            Image(systemName: "checkmark.circle.fill").imageScale(.small).foregroundStyle(HMDesign.success)
                .accessibilityLabel(t)
        } else { StatusPill(text: text) }
    }
}

struct StatusPill: View {
    let text: String?
    var label: String? = nil

    /// Hermes's state words in plain English ("draining" is a gateway finishing its current replies).
    static func words(_ raw: String) -> String {
        [
            "draining": "Finishing current replies", "starting": "Starting up", "restarting": "Restarting",
            "stopping": "Shutting down", "waiting": "Waiting", "claimed": "Picked up", "ok": "OK",
            "healthy": "Healthy", "degraded": "Partly working", "down": "Down", "unknown": "Unknown",
            "missed": "Missed", "connected": "Connected", "disconnected": "Disconnected",
        ][raw.lowercased()] ?? raw.capitalized
    }
    var body: some View {
        let t = text ?? "Unknown"
        let color: Color = switch t {
        case "ok", "completed", "delivered", "connected", "healthy": HMDesign.success
        case "running", "claimed": HMDesign.link
        case "failed", "error", "disconnected", "down": HMDesign.danger
        case "missed", "paused", "unknown", "degraded", "starting", "restarting", "draining", "waiting", "stopping": HMDesign.caution
        default: .secondary
        }
        if HMTheme.isThermocline {
            HMStatusChip(text: label ?? Self.words(t), color: color == .secondary ? HMDesign.text3 : color)
        } else {
            Text(label ?? Self.words(t)).font(.caption2.weight(.semibold)).padding(.horizontal, 7).padding(.vertical, 2)
                .foregroundStyle(color).background(color.opacity(0.15), in: Capsule())
        }
    }
}

private struct NewBadge: View {
    var body: some View {
        if HMTheme.isThermocline {
            HMTag(text: "New")
        } else {
            Text("NEW").font(.caption2.weight(.bold)).padding(.horizontal, 6).padding(.vertical, 1)
                .foregroundStyle(HMDesign.link).background(HMDesign.link.opacity(0.15), in: Capsule())
        }
    }
}

private struct RelTime: View {
    let date: Date?
    var body: some View {
        // A just-logged event can be a fraction of a second "in the future" when the phone's and the Mac's
        // clocks differ slightly; show that as now instead of "in 0 sec".
        if let date {
            Self.text(date)
        } else { Text("Unknown") }
    }

    /// " · 5d ago" for a metadata line, or nothing when the date is missing.
    static func suffix(_ date: Date?) -> Text { date == nil ? Text("") : Text(" · ") + text(date) }

    /// The same text as a `Text`, so it can join a sentence on one line.
    static func text(_ date: Date?) -> Text {
        guard let date else { return Text("Unknown") }
        let shown = date > .now && date.timeIntervalSinceNow < 5 ? Date.now : date
        // "2 min. ago" stays on one line: a wrapped metadata line must not leave "2" behind and start with "min."
        return Text(shown.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
            .replacingOccurrences(of: " ", with: "\u{00A0}"))
    }
}

private struct AgentRow: View {
    let agent: JV
    let botName: String
    @Environment(\.dynamicTypeSize) private var typeSize

    private var kind: String { agent["kind"].string ?? "" }
    private var agesAtRight: Bool { HMTheme.isThermocline && !typeSize.isAccessibilitySize }
    private var source: String? {
        if let label = agent["source_label"].string { return label }
        if kind == "phone" { return "Phone" }
        if kind == "cron" { return "Cron" }
        let raw = agent["source"].string ?? agent["surface"].string
        switch raw {
        case "local", "gui", "desktop": return "Desktop"
        case "bluebubbles", "imessage": return "iMessage"
        case "tui", "cli", "oneshot": return "CLI"
        default: return raw?.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: HMDesign.medium) {
            // Like the inbox, the kind symbol steps aside at accessibility sizes, where it would overlap the title.
            // In Thermocline the line below says what it is, and every title on the page starts on one edge.
            if !typeSize.isAccessibilitySize, !HMTheme.isThermocline {
                Image(systemName: ["chat": "bubble.left.and.bubble.right.fill", "subagent": "person.2.fill",
                                   "cron": "clock.fill", "phone": "iphone"][kind] ?? "bolt.fill")
                    .foregroundStyle(.tint).frame(width: 24).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: HMDesign.micro) {
                HStack(alignment: .firstTextBaseline, spacing: HMDesign.small) {
                    Text(agent["title"].string ?? (kind == "subagent" ? "Delegated task" : "Running chat"))
                        .font(HMDesign.rowTitle).foregroundStyle(HMDesign.ink).lineLimit(typeSize.isAccessibilitySize ? 5 : 2)
                    if agesAtRight, let started = agent["started_at"].date {
                        Spacer(minLength: HMDesign.micro)
                        Text(ActivityBadge.elapsed(max(0, Date.now.timeIntervalSince(started))).components(separatedBy: " ").first ?? "")
                            .font(HMDesign.data).monospacedDigit().foregroundStyle(HMDesign.accent).fixedSize()
                            .accessibilityLabel("Started " + started.formatted(.relative(presentation: .numeric)))
                    }
                }
                (Text([agent["model"].string.map { ModelName.short($0).components(separatedBy: " · ").first ?? $0 }, kind == "subagent" ? nil : source, botName]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")) + (agesAtRight ? Text("") : RelTime.suffix(agent["started_at"].date)))
                    .font(HMDesign.data).foregroundStyle(HMDesign.text2).lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                if !["subagent", "cron"].contains(kind), let sid = agent["session_id"].string, let bot = agent["profile"].string {
                    ContextMiniBar(profile: bot, session: sid)
                }
                if kind == "subagent" {
                    let layout = typeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: HMDesign.micro))
                        : AnyLayout(HStackLayout(spacing: HMDesign.small))
                    layout {
                        StatusPill(text: "subagent", label: "Subagent")
                        if let title = agent["parent_title"].string {
                            Text("in \(title)").font(HMDesign.metadata).foregroundStyle(HMDesign.text2)
                                .lineLimit(typeSize.isAccessibilitySize ? 5 : 2)
                        }
                    }
                }
            }
        }
    }
}

private struct JobRow: View {
    let job: JV
    let botName: String
    var showReason = false
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        let failing = StatusJobs.isFailing(job)
        let paused = job["paused"].bool
        // At accessibility sizes the state moves under the name, and nothing is cut: this row can be the page's first.
        let large = HMTheme.isThermocline && typeSize.isAccessibilitySize
        let head = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: HMDesign.micro)) : AnyLayout(HStackLayout(spacing: HMDesign.small))
        VStack(alignment: .leading, spacing: HMDesign.micro) {
            head {
                Text(job["name"].string ?? "Unnamed job").font(HMDesign.rowTitle).foregroundStyle(HMDesign.ink).lineLimit(large ? 4 : 1)
                if job["new"].bool { NewBadge() }
                if !large { Spacer(minLength: HMDesign.small) }
                if paused || job["last_status"].string != nil { StatusMark(text: paused ? "paused" : job["last_status"].string) }
            }
            line2
                .font(HMDesign.data).foregroundStyle(HMDesign.text2).lineLimit(large ? nil : 2)
            if failing {
                let streak = job["failure_streak"].int ?? 0
                let detail = [streak > 0 ? "\(streak)× failing" : nil, job["last_error"].string].compactMap { $0 }.joined(separator: " · ")
                if !detail.isEmpty {
                    Label(detail, systemImage: "exclamationmark.triangle.fill")
                        .font(HMDesign.metadata).hmProblem().lineLimit(large ? 6 : 2)
                }
            }
            if showReason, let why = job["paused_reason"].string { Text(why).font(HMDesign.metadata).foregroundStyle(HMDesign.text2).lineLimit(2) }
        }
    }

    /// bot · schedule · next run (or Overdue), one wrapped line of metadata.
    private var line2: Text {
        var t = Text([botName, job["schedule"].string].compactMap { $0 }.joined(separator: " · "))
        if !job["paused"].bool, let next = job["next_run_at"].date {
            t = t + Text(" · ") + Text(next < .now ? "Overdue " : "Next ") + RelTime.text(next)
        }
        return t
    }
}

enum StatusPulse { static let key = "hm.statusPulse" }

/// The last 60 checks of this gateway, newest on the right: a dot-matrix column per check. Height is how fast
/// it answered; a gap is a miss. The one bright thing on the page.
struct HeartbeatStrip: View {
    let beats: [AppModel.Beat]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Canvas { ctx, box in
                let cols = 60, rows = 5
                let cell = box.width / CGFloat(cols)
                let dot = min(cell * 0.62, box.height / CGFloat(rows) * 0.62)
                let pad = cols - beats.count
                for c in 0..<cols {
                    let b = c >= pad ? beats[c - pad] : nil
                    // Fast answers fill more of the column: <150 ms = 5 dots, >2 s = 1.
                    let lit: Int = {
                        guard let b, b.ok, let ms = b.ms else { return 0 }
                        return ms < 150 ? 5 : ms < 400 ? 4 : ms < 900 ? 3 : ms < 2000 ? 2 : 1
                    }()
                    for r in 0..<rows {
                        let on = rows - r <= lit
                        // Checks that have not happened yet are a baseline, not a wall of unlit dots.
                        if b == nil, HMTheme.isThermocline, r < rows - 1 { continue }
                        let color: Color = b == nil ? HMDesign.separator.opacity(0.5)
                            : b!.ok ? (on ? HMDesign.accent : HMDesign.separator) : (r == rows - 1 ? HMDesign.danger : HMDesign.separator)
                        let x = CGFloat(c) * cell + (cell - dot) / 2
                        let y = CGFloat(r) * (box.height / CGFloat(rows)) + (box.height / CGFloat(rows) - dot) / 2
                        ctx.fill(Path(roundedRect: CGRect(x: x, y: y, width: dot, height: dot), cornerRadius: dot * 0.25),
                                 with: .color(on && c == cols - 1 ? HMDesign.ink : color))
                    }
                }
            }
            .frame(height: 26)
            HStack {
                // Say what the two numbers are: how far back the strip reaches, and the latest answer time.
                if HMTheme.isThermocline {
                    Text(beats.isEmpty ? "Waiting for checks" : beats.count == 1 ? "Answer time, 1 check" : "Answer time, \(beats.count) checks").monospacedDigit()
                } else {
                    Text(beats.first.map { "Last \($0.at, style: .relative)" } ?? "Waiting for checks").monospacedDigit()
                }
                Spacer()
                if let last = beats.last {
                    Text(last.ms.map { "Latest \($0) ms" } ?? "No answer").monospacedDigit()
                }
            }
            .font(.system(.caption2, design: .monospaced)).foregroundStyle(HMDesign.text3)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    /// The caption's own words, then what was missed.
    private var spoken: String {
        let missed = beats.filter { !$0.ok }.count
        guard HMTheme.isThermocline else { return "Connection over the last \(beats.count) checks, \(missed) missed" }
        guard let last = beats.last else { return "Connection, waiting for checks" }
        return ["Connection over the last \(beats.count == 1 ? "check" : "\(beats.count) checks")", "\(missed) missed",
                last.ms.map { "latest answer in \($0) milliseconds" } ?? "no answer to the latest"].joined(separator: ", ")
    }
}

// MARK: - Restart

/// Restart Hermes or the phone's connection on the Mac without touching the Mac. Owner phones only.
struct RestartSection: View {
    @Environment(AppModel.self) private var app
    @State private var asking: Target?
    @State private var busy = false
    @State private var note: String?
    @State private var error: String?

    enum Target: String, Identifiable { case hermes, bridge; var id: String { rawValue } }

    var body: some View {
        Section(header: HMHeader("Restart"), footer: footer) {
            Button { asking = .hermes } label: {
                Label("Restart Hermes", systemImage: "arrow.clockwise.circle")
            }
            .disabled(busy)
            Button { asking = .bridge } label: {
                Label("Restart phone connection", systemImage: "antenna.radiowaves.left.and.right")
            }
            .disabled(busy)
            if let note { Label(note, systemImage: "checkmark.circle").font(HMDesign.metadata).foregroundStyle(HMDesign.text2) }
            if let error { Label(error, systemImage: "exclamationmark.triangle.fill").font(HMDesign.metadata).hmProblem() }
        }
        .hmRows()
        .confirmationDialog("Restart Hermes?", isPresented: dialog(.hermes), titleVisibility: .visible) {
            Button("Restart when replies finish") { go(.hermes, now: false) }
            Button("Restart now, stop replies", role: .destructive) { go(.hermes, now: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Use this when Hermes is stuck or after changing its settings. Waiting lets running replies and sub-agents finish first.")
        }
        .confirmationDialog("Restart the phone connection?", isPresented: dialog(.bridge), titleVisibility: .visible) {
            Button("Restart connection") { go(.bridge, now: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The bridge on your Mac restarts and the app reconnects in a few seconds. Hermes and its replies keep running.")
        }
    }

    private var footer: some View {
        Text("Hermes restarts on its own after a crash. Use these if it seems stuck.").foregroundStyle(HMDesign.text2)
    }

    private func dialog(_ t: Target) -> Binding<Bool> {
        Binding(get: { asking == t }, set: { if !$0 { asking = nil } })
    }

    private func go(_ target: Target, now: Bool) {
        asking = nil
        busy = true
        note = nil
        error = nil
        Task {
            defer { busy = false }
            do {
                let result = try await API.shared.restart(target.rawValue, now: now)
                note = result.message ?? "Restarting."
                for wait in [3, 5, 10] {
                    try? await Task.sleep(for: .seconds(wait))
                    await app.refreshHealth()
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
