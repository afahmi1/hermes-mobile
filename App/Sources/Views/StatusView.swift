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
                attention(p)
                if let p {
                    summary(p)
                    running(p)
                    changes(p)
                    jobs(p)
                    incidents(p)
                    recent(p)
                    gateway(p)
                    ProviderUsageSection()
                    tokens(p)
                } else if status.error == nil {
                    HStack { Spacer(); ProgressView("Loading status…"); Spacer() }.listRowBackground(Color.clear)
                }
                // Outside the payload: a stuck or crashed Hermes is exactly when the status dashboard is gone.
                if restartAllowed { RestartSection() }
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(.compact)
            .hmCanvas()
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

    /// One compact tile: tinted symbol, value, caption. A single accessibility element.
    @ScaledMetric(relativeTo: .body) private var iconHeight: CGFloat = 20

    private func tile(_ caption: String, _ value: String, _ symbol: String, _ tint: Color, badge: Bool = false) -> some View {
        VStack(spacing: HMTheme.isThermocline ? 3 : 2) {
            HMIcon(symbol).foregroundStyle(tint).imageScale(.medium).frame(height: iconHeight).accessibilityHidden(true)
            HStack(spacing: 3) {
                Text(value).font(HMDesign.number(.headline, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.65)
                if badge { NewBadge() }
            }
            if HMTheme.isThermocline {
                Text(caption).font(HMType.label).tracking(0.6).textCase(.uppercase).foregroundStyle(HMDesign.text3)
                    .lineLimit(1).truncationMode(.tail).minimumScaleFactor(0.85)
            } else {
                Text(caption).font(.caption2).foregroundStyle(HMDesign.text2).lineLimit(1).truncationMode(.tail)
            }
        }
        .frame(maxWidth: .infinity)
        .hmCard()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(caption)
        .accessibilityValue(badge ? "\(value), new" : value)
    }

    /// Neutral tile symbols: text-3 in Thermocline, the system's secondary in Classic.
    private var quiet: Color { HMTheme.isThermocline ? HMDesign.text3 : .secondary }

    /// One sentence for how everything is, then only the numbers that say something. Zeros stay out.
    @ViewBuilder private func summary(_ p: JV) -> some View {
        let g = p["gateway"], J = p["jobs"]
        let jobs = J["jobs"].array
        let failing = jobs.filter(isFailing).count
        let incidents = J["incidents"].array.count
        let health = (g["health"].string ?? "unknown").lowercased()
        let phase = (app.health?.phase ?? g["state"].string ?? "").lowercased()
        let name = API.shared.baseURL.map(SavedGateways.displayName) ?? "Your Mac"
        let running = p["agents"].array.count
        let heard = g["heartbeat_age_s"].double.map { max(0, Int($0.rounded())) }
        let (headline, tone): (String, Color) = {
            if health == "down" || phase == "stopped" { return ("\(name) is down", .red) }
            if phase == "draining" { return ("Finishing current replies, then restarting", .orange) }
            if ["starting", "restarting"].contains(phase) { return ("\(name) is restarting", .orange) }
            if failing > 0 || incidents > 0 || health == "degraded" { return ("\(name) needs a look", .orange) }
            return (running > 0 ? "\(name) is working" : "All good on \(name)", HMDesign.success)
        }()
        let detail: [String] = [
            running > 0 ? (running == 1 ? "1 reply running" : "\(running) replies running") : "Idle",
            heard.map { $0 <= 2 ? "heard just now" : $0 < 120 ? "heard \($0)s ago" : "last heard \($0 / 60) min ago" },
            "\(p["bots"].array.count) bots",
            failing > 0 ? "\(failing) failing job\(failing == 1 ? "" : "s")" : nil,
            incidents > 0 ? "\(incidents) incident\(incidents == 1 ? "" : "s")" : nil,
        ].compactMap { $0 }
        Section {
            HStack(alignment: .center, spacing: 14) {
                ZStack {
                    Circle().fill(tone.opacity(0.16)).frame(width: 44, height: 44)
                    Circle().fill(tone).frame(width: 12, height: 12)
                }
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(headline).font(.headline)
                    Text(detail.joined(separator: " · ")).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 6)
            .accessibilityElement(children: .combine)
            if pulse { HeartbeatStrip(beats: app.beats) }
            let tokens = J["tokens_24h"].array.reduce(0) { $0 + ($1["prompt"].int ?? 0) + ($1["completion"].int ?? 0) }
            let active = jobs.filter { !$0["paused"].bool }.count
            let stats: [(String, String)] = [
                active > 0 ? ("Scheduled", "\(active)") : nil,
                tokens > 0 ? ("Cron tokens 24h", Self.compact(tokens)) : nil,
            ].compactMap { $0 }
            if !stats.isEmpty {
            HStack(spacing: 0) {
                ForEach(stats, id: \.0) { s in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(s.1).font(.system(.title3, design: .rounded).weight(.semibold)).monospacedDigit()
                        Text(s.0).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            }
        }
    }

    @ViewBuilder private func legacySummary(_ p: JV) -> some View {
        let g = p["gateway"], J = p["jobs"]
        let jobs = J["jobs"].array
        let active = jobs.filter { !$0["paused"].bool }.count
        let failing = jobs.filter(isFailing).count
        let incidents = J["incidents"].array.count
        let tokens = J["tokens_24h"].array.reduce(0) { $0 + ($1["prompt"].int ?? 0) + ($1["completion"].int ?? 0) }
        let health = g["health"].string ?? "unknown"
        let gatewayName = API.shared.baseURL.map(SavedGateways.displayName) ?? "Gateway"
        let running = p["agents"].array.count
        let columns = Array(repeating: GridItem(.flexible(), spacing: HMDesign.small, alignment: .top), count: typeSize.isAccessibilitySize ? 2 : 4)
        Section {
            LazyVGrid(columns: columns, alignment: .center, spacing: HMDesign.medium) {
                tile(gatewayName, health.capitalized,
                     health == "healthy" ? "checkmark.circle.fill" : health == "down" ? "xmark.octagon.fill" : "exclamationmark.triangle.fill",
                     health == "healthy" ? HMDesign.success : health == "down" ? HMDesign.danger : HMDesign.caution)
                if let hb = g["heartbeat_age_s"].double {
                    let age = max(0, Int(hb.rounded()))
                    tile("Heartbeat", age == 0 ? "Now" : "\(age)s", hb > 120 ? "clock.badge.exclamationmark" : "clock", hb > 120 ? HMDesign.caution : quiet)
                }
                tile("Running", "\(running)", running == 0 ? "moon.zzz" : "play.circle.fill", running == 0 ? quiet : HMDesign.success)
                tile("Jobs", "\(active)", PrometheusIcon.clockRepeat.symbol, quiet)
                if failing > 0 { tile("Failing", "\(failing)", "exclamationmark.triangle.fill", HMDesign.danger) }
                tile("Incidents", "\(incidents)", incidents == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                     incidents == 0 ? HMDesign.success : HMDesign.danger)
                tile("Bots", "\(p["bots"].array.count)", PrometheusIcon.botFilled.symbol, quiet,
                     badge: p["bots"].array.contains(where: { $0["new"].bool }))
                tile("Tokens 24h", Self.compact(tokens), "number.circle", quiet)
            }
            .padding(.vertical, HMDesign.micro)
            .listRowInsets(HMTheme.isThermocline ? EdgeInsets(top: HMDesign.micro, leading: 0, bottom: HMDesign.small, trailing: 0)
                           : EdgeInsets(top: HMDesign.small, leading: HMDesign.medium, bottom: HMDesign.small, trailing: HMDesign.medium))
            // Thermocline: the tiles are glass cards straight on the depth field, not cards inside a card.
            .listRowBackground(HMTheme.isThermocline ? Color.clear : nil)
        }
    }

    // MARK: sections

    private func sectionHeading(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: HMDesign.small) {
            if HMTheme.isThermocline { LateralLine() }
            HMHeader(title)
        }
    }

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
                        Image(systemName: ["removed": "minus.circle.fill", "renamed": "pencil.circle.fill"][e["type"].string ?? ""] ?? "plus.circle.fill")
                            .foregroundStyle(e["type"].string == "removed" ? HMDesign.text2 : e["type"].string == "renamed" ? HMDesign.link : HMDesign.success)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: HMDesign.micro) {
                            Text(e["name"].string ?? "Unnamed").font(HMDesign.rowTitle).lineLimit(1)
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
        let top = StatusJobs.top(all)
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
            if all.count > StatusJobs.defaultLimit {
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
        } header: { Text("Scheduled jobs · \(all.filter { !$0["paused"].bool }.count) on").id("jobs") }.hmRows()
        }
    }

    @ViewBuilder private func incidents(_ p: JV) -> some View {
        let inc = p["jobs"]["incidents"].array
        if !inc.isEmpty {
            Section(header: sectionHeading("Open incidents")) {
                capped("incidents", inc, limit: 5) { i in
                    VStack(alignment: .leading, spacing: HMDesign.micro) {
                        AdaptiveTitleRow {
                            Text(i["name"].string ?? "Unnamed incident").font(HMDesign.rowTitle)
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
            }.hmRows()
        }
    }

    @ViewBuilder private func recent(_ p: JV) -> some View {
        let rec = Array(p["jobs"]["recent"].array.prefix(10))
        if !rec.isEmpty {
            Section(header: HMHeader("Recent runs")) {
                capped("recent", rec, limit: 5) { r in
                    VStack(alignment: .leading, spacing: HMDesign.micro) {
                        HStack(spacing: HMDesign.small) {
                            Text(r["name"].string ?? "Unnamed run").font(HMDesign.rowTitle).lineLimit(1)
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
            let shown = date > .now && date.timeIntervalSinceNow < 5 ? Date.now : date
            Text(shown, format: .relative(presentation: .numeric, unitsStyle: .abbreviated))
        } else { Text("Unknown") }
    }

    /// " · 5d ago" for a metadata line, or nothing when the date is missing.
    static func suffix(_ date: Date?) -> Text { date == nil ? Text("") : Text(" · ") + text(date) }

    /// The same text as a `Text`, so it can join a sentence on one line.
    static func text(_ date: Date?) -> Text {
        guard let date else { return Text("Unknown") }
        let shown = date > .now && date.timeIntervalSinceNow < 5 ? Date.now : date
        return Text(shown, format: .relative(presentation: .numeric, unitsStyle: .abbreviated))
    }
}

private struct AgentRow: View {
    let agent: JV
    let botName: String
    @Environment(\.dynamicTypeSize) private var typeSize

    private var kind: String { agent["kind"].string ?? "" }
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
            Image(systemName: ["chat": "bubble.left.and.bubble.right.fill", "subagent": "person.2.fill",
                               "cron": "clock.fill", "phone": "iphone"][kind] ?? "bolt.fill")
                .foregroundStyle(.tint).frame(width: 24).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: HMDesign.micro) {
                Text(agent["title"].string ?? (kind == "subagent" ? "Delegated task" : "Running chat"))
                    .font(HMDesign.rowTitle).lineLimit(2)
                (Text([agent["model"].string.map(SessionRow.shortModel), kind == "subagent" ? nil : source, botName]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")) + RelTime.suffix(agent["started_at"].date))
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
                            Text("in \(title)").font(HMDesign.metadata).foregroundStyle(HMDesign.text2).lineLimit(2)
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
    var body: some View {
        let failing = StatusJobs.isFailing(job)
        let paused = job["paused"].bool
        VStack(alignment: .leading, spacing: HMDesign.micro) {
            HStack(spacing: HMDesign.small) {
                Text(job["name"].string ?? "Unnamed job").font(HMDesign.rowTitle).lineLimit(1)
                if job["new"].bool { NewBadge() }
                Spacer(minLength: HMDesign.small)
                if paused || job["last_status"].string != nil { StatusMark(text: paused ? "paused" : job["last_status"].string) }
            }
            line2
                .font(HMDesign.data).foregroundStyle(HMDesign.text2).lineLimit(2)
            if failing {
                let streak = job["failure_streak"].int ?? 0
                let detail = [streak > 0 ? "\(streak)× failing" : nil, job["last_error"].string].compactMap { $0 }.joined(separator: " · ")
                if !detail.isEmpty {
                    Label(detail, systemImage: "exclamationmark.triangle.fill")
                        .font(HMDesign.metadata).hmProblem().lineLimit(2)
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
                        let color: Color = b == nil ? HMDesign.separator.opacity(0.5)
                            : b!.ok ? (on ? HMDesign.accent : HMDesign.separator) : (r == rows - 1 ? Color.red.opacity(0.8) : HMDesign.separator)
                        let x = CGFloat(c) * cell + (cell - dot) / 2
                        let y = CGFloat(r) * (box.height / CGFloat(rows)) + (box.height / CGFloat(rows) - dot) / 2
                        ctx.fill(Path(roundedRect: CGRect(x: x, y: y, width: dot, height: dot), cornerRadius: dot * 0.25),
                                 with: .color(on && c == cols - 1 ? HMDesign.ink : color))
                    }
                }
            }
            .frame(height: 26)
            HStack {
                Text(beats.first.map { "\($0.at, style: .relative)" } ?? "Waiting for checks").monospacedDigit()
                Spacer()
                if let last = beats.last {
                    Text(last.ms.map { "\($0) ms" } ?? "no answer").monospacedDigit()
                }
            }
            .font(.system(.caption2, design: .monospaced)).foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Connection over the last \(beats.count) checks, \(beats.filter { !$0.ok }.count) missed")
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
        Text("Hermes restarts on its own after a crash. Use these if it seems stuck.")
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
