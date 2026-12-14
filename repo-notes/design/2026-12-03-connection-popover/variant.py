#!/usr/bin/env python3
"""variant.py <now|A|B|C>: write one variant of the connection popover's top block into the worktree."""
import pathlib
import subprocess
import sys

ROOT = pathlib.Path.home() / "Developer/prometheus-design-ab"
FILE = ROOT / "App/Sources/HermesMobileApp.swift"
START = "                Text(state.label).font(.headline)\n"
END = "                if !app.checkedConnection {\n"

URL = 'Text(API.shared.baseURL?.absoluteString ?? "Hermes gateway")'

A = '''                HStack(spacing: 8) {
                    Circle().fill(state.color).frame(width: 8, height: 8).accessibilityHidden(true)
                    Text(state.label).font(.headline)
                }
                URLTEXT.textSelection(.enabled).font(HMType.meta).foregroundStyle(HMDesign.text2)
                    .lineLimit(1).truncationMode(.middle)
                if let battery {
                    let fill = battery.warning ? HMDesign.danger : HMDesign.accent
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("\\(battery.percent)%").font(HMType.mono(.title2, weight: .medium)).foregroundStyle(HMDesign.ink)
                            Spacer(minLength: 12)
                            Text(battery.description + (battery.lowPower ? " · Low Power" : ""))
                                .font(.footnote).foregroundStyle(battery.warning ? HMDesign.warningText : HMDesign.text2)
                                .multilineTextAlignment(.trailing)
                        }
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(HMDesign.separator)
                                Capsule().fill(fill).frame(width: max(4, geo.size.width * CGFloat(battery.percent) / 100))
                            }
                        }
                        .frame(height: 4)
                        let facts = [battery.health.map { "Health \\($0)%" }, battery.cycles.map { "\\($0) cycles" }].compactMap { $0 }
                        if !facts.isEmpty { Text(facts.joined(separator: " · ")).hmLabel() }
                    }
                    .padding(12)
                    .background(HMDesign.card.opacity(0.7), in: RoundedRectangle(cornerRadius: HMDesign.panelRadius, style: .continuous))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(batterySpoken(battery))
                }
                if let at = app.lastHealthCheck {
                    Text("Last response \\(at, style: .relative) ago").font(.caption).foregroundStyle(HMDesign.text2)
                }
'''

B = '''                Text("Gateway").hmLabel()
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 9) {
                    GridRow {
                        Text("Status").foregroundStyle(HMDesign.text2)
                        HStack(spacing: 6) {
                            Circle().fill(state.color).frame(width: 7, height: 7).accessibilityHidden(true)
                            Text(state.label).fontWeight(.medium)
                        }
                    }
                    GridRow {
                        Text("Address").foregroundStyle(HMDesign.text2)
                        URLTEXT.textSelection(.enabled).font(HMType.meta).lineLimit(1).truncationMode(.middle)
                    }
                    if let battery {
                        Divider().gridCellColumns(2)
                        GridRow {
                            Text("Battery").foregroundStyle(HMDesign.text2)
                            HStack(spacing: 6) {
                                Image(systemName: battery.symbol).foregroundStyle(battery.warning ? HMDesign.danger : HMDesign.ink)
                                Text("\\(battery.percent)%").font(HMType.data.weight(.medium))
                                Text(battery.description).foregroundStyle(battery.warning ? HMDesign.warningText : HMDesign.text2)
                            }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(batterySpoken(battery))
                        if battery.lowPower {
                            GridRow { Text("Power").foregroundStyle(HMDesign.text2); Text("Low Power Mode") }
                        }
                        let facts = [battery.health.map { "\\($0)%" }, battery.cycles.map { "\\($0) cycles" }].compactMap { $0 }
                        if !facts.isEmpty {
                            GridRow {
                                Text("Health").foregroundStyle(HMDesign.text2)
                                Text(facts.joined(separator: " · ")).font(HMType.data)
                            }
                            .accessibilityHidden(true)
                        }
                    }
                    if let at = app.lastHealthCheck {
                        Divider().gridCellColumns(2)
                        GridRow {
                            Text("Checked").foregroundStyle(HMDesign.text2)
                            Text("\\(at, style: .relative) ago")
                        }
                    }
                }
'''

C = '''                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Circle().fill(state.color).frame(width: 8, height: 8).accessibilityHidden(true)
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                    Text(state.label).font(.headline)
                    Spacer(minLength: 12)
                    if let battery {
                        Label("\\(battery.percent)%", systemImage: battery.symbol)
                            .font(HMType.data.weight(.medium))
                            .foregroundStyle(battery.warning ? HMDesign.danger : HMDesign.ink)
                            .accessibilityLabel(batterySpoken(battery))
                    }
                }
                if let battery {
                    let facts = [battery.description, battery.lowPower ? "Low Power Mode" : nil,
                                 battery.health.map { "health \\($0)%" }].compactMap { $0 }
                    Text(facts.joined(separator: " · ")).foregroundStyle(battery.warning ? HMDesign.warningText : HMDesign.ink)
                        .accessibilityHidden(true)
                }
                URLTEXT.textSelection(.enabled).font(HMType.meta).foregroundStyle(HMDesign.text2)
                    .lineLimit(1).truncationMode(.middle)
                if let at = app.lastHealthCheck {
                    Text("Last response \\(at, style: .relative) ago").font(.caption).foregroundStyle(HMDesign.text3)
                }
'''

HELPER_ANCHOR = "    private func named(_ label: String) -> String {\n"
HELPER = '''    /// One spoken sentence for the battery: level, what it is doing, then health and cycles.
    private func batterySpoken(_ battery: GatewayBattery) -> String {
        var parts = ["Gateway battery, \\(battery.percent) percent", battery.description]
        if battery.lowPower { parts.append("Low Power Mode") }
        if let health = battery.health { parts.append("Battery health \\(health)%") }
        if let cycles = battery.cycles { parts.append("\\(cycles) cycles") }
        return parts.joined(separator: ", ")
    }

'''


def main():
    which = sys.argv[1]
    subprocess.run(["git", "-C", str(ROOT), "checkout", "--", str(FILE)], check=True)
    if which == "now":
        return
    src = FILE.read_text()
    a, b = src.index(START), src.index(END)
    body = {"A": A, "B": B, "C": C}[which].replace("URLTEXT", URL)
    src = src[:a] + body + src[b:]
    src = src.replace(HELPER_ANCHOR, HELPER + HELPER_ANCHOR, 1)
    FILE.write_text(src)


main()
