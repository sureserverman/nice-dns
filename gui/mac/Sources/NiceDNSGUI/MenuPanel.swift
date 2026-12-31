// The menu-bar panel: what the status item opens. The window's headline and
// problem card, the path as one line, the bridges switch with its cost, the
// everyday actions, then the ways to the window and to Settings, and Quit. Its
// words are the kit's (`panelBody`), so it can never disagree with the window,
// and it has no control the window lacks. While an action runs its header says
// so and its controls wait.
import AppKit
import NiceDNSKit
import SwiftUI

struct MenuPanel: View {
    @ObservedObject var model: AppModel
    /// Closes the popover (Open, Quit and the actions that leave the app).
    let close: () -> Void
    let openWindow: () -> Void
    let openSettings: () -> Void

    static let width: CGFloat = 360

    var body: some View {
        let p = model.panel
        VStack(alignment: .leading, spacing: 0) {
            header(p.header)
                .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 12)
            if let c = p.card {
                ProblemCardView(model: model, card: c)
                    .padding(.horizontal, 16).padding(.bottom, 12)
            }
            if let s = model.status {
                pathText(s)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Palette.tint(.neutral)))
                    .padding(.horizontal, 16).padding(.bottom, 14)
                    .accessibilityLabel("Path: \(pathLine(s))")
            }
            Divider()
            if model.installed {
                if p.differentVersion {
                    // It is installed from the window's banner.
                    PanelRow(title: "A different version is available", symbol: "chevron.right") { close(); openWindow() }
                }
                bridges
                if p.runChecks {
                    PanelRow(title: "Run checks", enabled: !model.busy) { model.request(Placement.healthRun) }
                }
                PanelRow(title: "Open Pi-hole admin", symbol: "arrow.up.right.square", enabled: !model.busy) {
                    model.request(Placement.openAdmin)
                    close()
                }
                if p.card?.fix?.id != Placement.restart {
                    PanelRow(title: "Restart everything", enabled: !model.busy) { model.request(Placement.restart) }
                }
            } else if model.notInstalled && model.keptSource {
                PanelRow(title: "Install nice-dns", enabled: !model.busy) { model.request(Placement.install) }
            }
            Divider()
            PanelRow(title: "Open nice-dns", shortcut: "⌘O") { close(); openWindow() }
            if model.installed { PanelRow(title: "Settings…", shortcut: "⌘,") { close(); openSettings() } }
            PanelRow(title: "Quit", shortcut: "⌘Q") { close(); NSApp.terminate(nil) }
        }
        .padding(.bottom, 6)
        .frame(width: MenuPanel.width)
        .tint(Palette.accent)
    }

    /// The headline, compact. While an action runs: a spinner, its present-tense
    /// title and the step it is in.
    private func header(_ h: Hero) -> some View {
        HStack(alignment: .center, spacing: 12) {
            if model.busy {
                ProgressView().controlSize(.regular).frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(runningTitle(model.paneID)).font(.system(size: 15, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                    if let s = model.paneProgress.current {
                        Text("Step \(s.n) of \(s.of): \(s.title)").font(.system(size: 12)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if !model.paneLatest.isEmpty {
                        Text(model.paneLatest).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.tail)
                    }
                }
            } else {
                ZStack {
                    Circle().fill(Palette.tint(h.level.tone))
                    Image(systemName: h.level.heroSymbol).font(.system(size: 20)).foregroundStyle(Palette.icon(h.level.tone))
                }
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(h.title).font(.system(size: 15, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                    if !h.subtitle.isEmpty {
                        Text(h.subtitle).font(.system(size: 12)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            Spacer(minLength: 0)
        }
    }

    /// The path as one line: regular labels, accent chevrons between them.
    private func pathText(_ s: Status) -> Text {
        let parts = pathParts(s)
        var t = Text(parts[0]).font(.system(size: 13))
        for p in parts.dropFirst() {
            t = t + Text("  ›  ").font(.system(size: 13, weight: .semibold)).foregroundColor(Palette.accentText)
                + Text(p).font(.system(size: 13))
        }
        return t
    }

    private var bridges: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Tor bridges").font(.system(size: 13, weight: .medium))
                Text(bridgesCostLine).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("Tor bridges", isOn: Binding(get: { model.bridgesOn }, set: { model.setBridges($0) }))
                .toggleStyle(.switch).labelsHidden().tint(Palette.switchOn)
                .disabled(model.busy)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
    }
}

/// A row of the panel: a title, and a symbol or a shortcut at the end; the
/// whole row is the button, and it lights up under the pointer like a menu item.
struct PanelRow: View {
    let title: String
    var symbol: String?
    var shortcut: String?
    var enabled = true
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title).font(.system(size: 13))
                Spacer()
                if let s = symbol { Image(systemName: s).foregroundStyle(.secondary) }
                if let k = shortcut { Text(k).font(.system(size: 12)).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 16).padding(.vertical, 7)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6).fill(hover && enabled ? Color.primary.opacity(0.08) : .clear).padding(.horizontal, 6))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
        .onHover { hover = $0 }
    }
}
