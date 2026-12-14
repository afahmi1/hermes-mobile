#!/usr/bin/env python3
"""variant.py <now|A|B|C>: how the Status overview card stands apart, on the committed base."""
import pathlib, subprocess, sys
ROOT = pathlib.Path("/Users/zaydk/.t3/worktrees/Prometheus/zayd-design-pass-d74746508a1a789b")
FILE = ROOT / "App/Sources/Views/StatusView.swift"
subprocess.run(["git", "-C", ROOT, "checkout", "--", str(FILE)], check=True)
v = sys.argv[1]
if v == "now": sys.exit(0)
s = FILE.read_text()
END = "            }\n            }\n        }\n    }\n\n    @ViewBuilder private func legacySummary"
assert s.count(END) == 1
mod = {
    # A · one surface: the overview is a row group like every other section.
    "A": "        }\n        .hmRows()\n",
    # B · glass: the overview floats as the one glass card over the canvas; the lists below stay solid.
    "B": "        }\n        .listRowBackground(HMTheme.isThermocline ? HMGlassFill(shape: Rectangle()) : nil)\n",
    # C · on the canvas: no card; the sentence, strip and numbers sit straight on the page above the lists.
    "C": "        }\n        .listRowBackground(HMTheme.isThermocline ? Color.clear : nil)\n        .listRowSeparatorTint(HMTheme.isThermocline ? Thermocline.line : nil)\n",
}[v]
s = s.replace(END, "            }\n            }\n" + mod + "    }\n\n    @ViewBuilder private func legacySummary")
FILE.write_text(s)
print("wrote", v)
