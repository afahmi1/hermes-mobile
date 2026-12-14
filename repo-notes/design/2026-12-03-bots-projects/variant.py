#!/usr/bin/env python3
"""variant.py <now|A|B|C>: what a bot row says about the bot, on the committed base."""
import pathlib, subprocess, sys
ROOT = pathlib.Path("/Users/zaydk/.t3/worktrees/Prometheus/zayd-design-pass-d74746508a1a789b")
FILE = ROOT / "App/Sources/Views/BotsView.swift"
subprocess.run(["git", "-C", ROOT, "checkout", "--", str(FILE)], check=True)
v = sys.argv[1]
if v == "now": sys.exit(0)
s = FILE.read_text()
OLD = '''                Text("\\(bot.model) · \\(bot.provider)").font(HMDesign.data)
                    .foregroundStyle(HMTheme.isThermocline ? HMDesign.text3 : HMDesign.text2).lineLimit(large ? 4 : 2)
                if !bot.skills.isEmpty {
                    Text(bot.skills.prefix(4).joined(separator: ", ") + (bot.skills.count > 4 ? " +\\(bot.skills.count - 4)" : ""))
                        .font(HMDesign.data).foregroundStyle(HMTheme.isThermocline ? HMDesign.text3 : HMDesign.text2).lineLimit(large ? 4 : 1)
                }
'''
assert s.count(OLD) == 1
FRIENDLY = '[ModelName.short(bot.model).components(separatedBy: " · ").first ?? bot.model, ProviderUsageSection.displayName(bot.provider)].joined(separator: " · ")'
META = 'HMTheme.isThermocline ? HMDesign.text3 : HMDesign.text2'
NEW = {
# A · names: the model and provider as the inbox and Status say them; skill names stay.
"A": f'''                Text({FRIENDLY}).font(HMDesign.data)
                    .foregroundStyle({META}).lineLimit(large ? 4 : 2)
                if !bot.skills.isEmpty {{
                    Text(bot.skills.prefix(4).joined(separator: ", ") + (bot.skills.count > 4 ? " +\\(bot.skills.count - 4)" : ""))
                        .font(HMDesign.data).foregroundStyle({META}).lineLimit(large ? 4 : 1)
                }}
''',
# B · counts: one mono line, model and provider then how many skills; names live in the bot's page.
"B": f'''                Text(([{FRIENDLY}] + (bot.skills.isEmpty ? [] : [bot.skills.count == 1 ? "1 skill" : "\\(bot.skills.count) skills"]))
                    .joined(separator: " · ")).font(HMDesign.data)
                    .foregroundStyle({META}).lineLimit(large ? 4 : 2)
''',
# C · purpose: what the bot is for, and the model in words; nothing else on the row.
"C": f'''                Text({FRIENDLY}).font(HMDesign.data)
                    .foregroundStyle({META}).lineLimit(large ? 4 : 1)
''',
}[v]
s = s.replace(OLD, NEW)
FILE.write_text(s)
print("wrote", v)
