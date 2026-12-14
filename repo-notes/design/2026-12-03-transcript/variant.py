#!/usr/bin/env python3
"""variant.py <now|A|B|C>: write one approval-sheet variant onto the committed base."""
import pathlib, subprocess, sys
ROOT = pathlib.Path("/Users/zaydk/.t3/worktrees/Prometheus/zayd-design-pass-d74746508a1a789b")
FILE = ROOT / "App/Sources/Views/ChatView.swift"
subprocess.run(["git", "-C", ROOT, "checkout", "--", str(FILE)], check=True)
v = sys.argv[1]
if v == "now": sys.exit(0)
s = FILE.read_text()
START = "    var body: some View {\n        NavigationStack {\n            Form {\n                Section { Text(req.description) }.hmRows()\n"
END = "    private func label(_ c: String) -> String {\n"
i = s.index(START); j = s.index(END, i)

COMMAND_SECTION = '''                if !req.command.isEmpty {
                    Section(header: HMHeader("Command")) { Text(req.command).font(.system(.footnote, design: .monospaced)).textSelection(.enabled) }.hmRows()
                }
                if let error { Label(error, systemImage: "exclamationmark.triangle") }
'''
TAIL = '''            .disabled(busy)
            .hmCanvas()
            .navigationTitle("Approve?")
            .navigationBarTitleDisplayMode(.inline)
        }
        // At accessibility sizes a half-height sheet hides every choice below the fold.
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium])
        .interactiveDismissDisabled()
    }

    /// The narrowest grant is the one to reach for: once, then this chat, then always.
    private var primary: String? { ["once", "session", "always"].first(where: req.choices.contains) ?? req.choices.first { $0 != "deny" } }

'''
A = '''    var body: some View {
        NavigationStack {
            Form {
                Section { Text(req.description) }.hmRows()
''' + COMMAND_SECTION + '''                Section {
                    ForEach(req.choices, id: \\.self) { c in
                        Button(role: c == "deny" ? .destructive : nil) { answer(c) } label: {
                            if HMTheme.isThermocline && c == "deny" {
                                Label(label(c), systemImage: "xmark.circle").hmProblem()
                            } else {
                                Text(label(c)).fontWeight(c == primary ? .semibold : .regular)
                            }
                        }
                    }
                }.hmRows()
            }
            .listSectionSpacing(.compact)
            .contentMargins(.top, HMDesign.small, for: .scrollContent)
''' + TAIL

B = '''    var body: some View {
        NavigationStack {
            Form {
                Section { Text(req.description) }.hmRows()
''' + COMMAND_SECTION + '''            }
            .listSectionSpacing(.compact)
            .contentMargins(.top, HMDesign.small, for: .scrollContent)
            // The decision never scrolls away: the choices sit in a bar under the request.
            .safeAreaInset(edge: .bottom, spacing: 0) { decisionBar }
''' + TAIL + '''    private var decisionBar: some View {
        let others = req.choices.filter { $0 != "deny" && $0 != primary }
        let pair = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: HMDesign.small)) : AnyLayout(HStackLayout(spacing: HMDesign.small))
        return VStack(spacing: HMDesign.small) {
            ForEach(others, id: \\.self) { c in
                Button { answer(c) } label: { Text(label(c)).frame(maxWidth: .infinity) }.hmButton(.quiet, classic: .bordered)
            }
            pair {
                if req.choices.contains("deny") {
                    Button(role: .destructive) { answer("deny") } label: {
                        Label("Deny", systemImage: "xmark.circle").labelStyle(HMTintedIconLabel(icon: HMDesign.danger)).frame(maxWidth: .infinity)
                    }.hmButton(.quiet, classic: .bordered)
                }
                if let primary {
                    Button { answer(primary) } label: { Text(label(primary)).frame(maxWidth: .infinity) }.hmProminent()
                }
            }
        }
        .padding(.horizontal, HMDesign.gutter).padding(.top, HMDesign.medium).padding(.bottom, HMDesign.small)
        .disabled(busy)
    }

'''

C = '''    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: HMDesign.medium) {
                    // The request reads like the transcript: unboxed, then the exact command in a code well.
                    Text(req.description).font(.title3.weight(.semibold)).foregroundStyle(HMDesign.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !req.command.isEmpty {
                        Text(req.command).font(HMType.mono(.footnote)).textSelection(.enabled)
                            .padding(HMDesign.medium).frame(maxWidth: .infinity, alignment: .leading)
                            .background(HMTheme.isThermocline ? Thermocline.surface3 : Color(.tertiarySystemFill),
                                        in: RoundedRectangle(cornerRadius: HMDesign.panelRadius, style: .continuous))
                            .accessibilityLabel("Command: " + req.command)
                    }
                    if let error { Label(error, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(HMDesign.dangerText) }
                    // Equal weight: no choice is pre-selected by emphasis.
                    VStack(spacing: HMDesign.small) {
                        ForEach(req.choices, id: \\.self) { c in
                            Button(role: c == "deny" ? .destructive : nil) { answer(c) } label: {
                                Group {
                                    if c == "deny" { Label(label(c), systemImage: "xmark.circle").labelStyle(HMTintedIconLabel(icon: HMDesign.danger)) }
                                    else { Text(label(c)) }
                                }.frame(maxWidth: .infinity)
                            }.hmButton(.quiet, classic: .bordered)
                        }
                    }
                    .padding(.top, HMDesign.small)
                }
                .padding(HMDesign.gutter)
            }
''' + TAIL
body = {"A": A, "B": B, "C": C}[v]
s = s[:i] + body + s[j:]
FILE.write_text(s)
print("wrote", v)
