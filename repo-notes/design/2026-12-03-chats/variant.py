#!/usr/bin/env python3
"""variant.py <now|A|B|C>: write one pin-state variant of the chats row onto the committed base."""
import pathlib, subprocess, sys
ROOT = pathlib.Path("/Users/zaydk/.t3/worktrees/Prometheus/zayd-design-pass-d74746508a1a789b")
FILE = ROOT / "App/Sources/Views/ChatListView.swift"
subprocess.run(["git", "-C", ROOT, "checkout", "--", str(FILE)], check=True)
v = sys.argv[1]
if v == "now":
    sys.exit(0)
s = FILE.read_text()
PINS_START = "                if session.pinned == true || session.pinnedMessages > 0 {\n"
PINS_END = "                    .font(HMDesign.metadata).foregroundStyle(HMDesign.text2)\n                }\n"
i = s.index(PINS_START); j = s.index(PINS_END, i) + len(PINS_END)
pins_block = s[i:j]
COUNT = 'session.pinnedMessages == 1 ? "1 pinned message" : "\\(session.pinnedMessages) pinned messages"'

def rep(a, b):
    global s
    assert s.count(a) == 1, a
    s = s.replace(a, b)

if v == "A":
    # A · labeled: the section says Pinned; the row keeps only what the section can't (pinned messages).
    new = pins_block.replace("if session.pinned == true || session.pinnedMessages > 0 {",
                             "if showsPinned || session.pinnedMessages > 0 {")
    new = new.replace("                        if session.pinned == true {", "                        if showsPinned {")
    s = s[:i] + new + s[j:]
    rep("    private var metadata: [String] {",
        "    /// Pinned is worth a word only where no Pinned label sits above the row (search results).\n"
        "    private var showsPinned: Bool { session.pinned == true && !pinnedBySection }\n\n"
        "    private var metadata: [String] {")
elif v == "B":
    # B · one line: pin facts become words in the mono meta line; no icon row.
    s = s[:i] + s[j:]
    rep("        if let cost = session.cost?.rowLabel { parts.append(cost) }\n        return parts",
        "        if session.pinned == true && !pinnedBySection { parts.append(\"Pinned\") }\n"
        f"        if session.pinnedMessages > 0 {{ parts.append({COUNT}) }}\n"
        "        if let cost = session.cost?.rowLabel { parts.append(cost) }\n        return parts")
elif v == "C":
    # C · mark: a pin glyph and count trail the meta line; words only for VoiceOver.
    s = s[:i] + s[j:]
    rep('''                Text(metadata.joined(separator: " · "))
                    .font(HMDesign.data).foregroundStyle(HMTheme.isThermocline ? HMDesign.text3 : HMDesign.text2)
                    .lineLimit(large ? 4 : 2).truncationMode(.middle)
                    .accessibilityLabel(spokenMetadata)''',
'''                HStack(alignment: .firstTextBaseline, spacing: HMDesign.small) {
                    Text(metadata.joined(separator: " · "))
                        .lineLimit(large ? 4 : 2).truncationMode(.middle)
                        .accessibilityLabel(spokenMetadata)
                    if (session.pinned == true && !pinnedBySection) || session.pinnedMessages > 0 {
                        HStack(spacing: 3) {
                            if session.pinned == true && !pinnedBySection { PIcon(.pinFilled, relativeTo: .footnote) }
                            if session.pinnedMessages > 0 {
                                PIcon(.pin, relativeTo: .footnote)
                                Text("\\(session.pinnedMessages)").monospacedDigit()
                            }
                        }
                        .foregroundStyle(HMDesign.text2)
                        .fixedSize()
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(pinSpoken)
                    }
                }
                .font(HMDesign.data).foregroundStyle(HMTheme.isThermocline ? HMDesign.text3 : HMDesign.text2)''')
    rep("    private var metadata: [String] {",
        "    private var pinSpoken: String {\n"
        "        var parts: [String] = []\n"
        "        if session.pinned == true && !pinnedBySection { parts.append(\"Pinned\") }\n"
        f"        if session.pinnedMessages > 0 {{ parts.append({COUNT}) }}\n"
        "        return parts.joined(separator: \", \")\n    }\n\n"
        "    private var metadata: [String] {")
FILE.write_text(s)
print("wrote", v)
