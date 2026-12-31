// Settings: what is installed, and how to change it. The stack's two
// selectors, the version and the update check, and maintenance (Uninstall is
// the last row on purpose). A window of its own, opened by the gear and ⌘,.
import AppKit
import NiceDNSKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let s = model.status { sections(s) }
        }
        .padding(24)
        .frame(width: 600, alignment: .leading)
        .background(Palette.window)
        .tint(Palette.accent)
        .sheet(item: model.question(in: .settings)) { c in ConfirmSheet(model: model, confirm: c) }
    }

    @ViewBuilder private func sections(_ status: Status) -> some View {
        section("Stack") {
            ForEach(Array(StackChoice.all.enumerated()), id: \.element.kind) { i, c in
                if i > 0 { Divider() }
                ChoiceRow(model: model, choice: c)
            }
            Divider()
            Text(StackChoice.footer)
                .font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 18).padding(.vertical, 11)
        }
        section("Version") {
            let v = versionRowParts(status)
            ControlRow(title: v.title, subtitle: v.subtitle, commit: v.commit) {
                Button("Copy build details") { copyToPasteboard(buildDetails(status)) }.buttonStyle(FlatButtonStyle())
            }
            Divider()
            UpdateRowView(model: model, status: status)
            if helperMissing(status) {
                Divider()
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: Tone.attention.symbol).foregroundStyle(Palette.icon(.attention)).frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Root helper is missing").font(.system(size: 14, weight: .medium))
                        Text("Actions that need root will ask in a terminal.").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 18).padding(.vertical, 13)
            }
        }
        section("Maintenance") {
            ControlRow(title: "Restart everything", subtitle: "Tor reconnects in about a minute.") {
                Button("Restart") { model.request(Placement.restart, from: .settings) }.disabled(model.busy)
            }
            Divider()
            ControlRow(title: "Reinstall", subtitle: "Choose the branch, proxy and Pi-hole image.") {
                Button("Reinstall…") { model.request(Placement.reinstall, from: .settings) }.disabled(model.busy)
            }
            Divider()
            ControlRow(title: "Uninstall nice-dns", subtitle: "Gives DNS back to the system, then removes the stack and this app.") {
                // A text button in the destructive colour, not filled: it is the last row on purpose.
                Button("Uninstall…") { model.request(Placement.uninstall, from: .settings) }
                    .buttonStyle(.borderless).foregroundStyle(Palette.destructive).disabled(model.busy)
            }
        }
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ rows: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(title)
            Card { rows() }
        }
    }
}

/// A selector: the proxy or the Pi-hole flavour, set to what the status
/// says, or to the choice asked about or running. Unknown and disabled when
/// the status names neither choice; disabled while any action runs.
struct ChoiceRow: View {
    @ObservedObject var model: AppModel
    let choice: StackChoice

    var body: some View {
        let shown = model.shown(choice)
        ControlRow(title: choice.title, subtitle: choice.subtitle) {
            if let shown {
                Picker(choice.title, selection: Binding(get: { shown }, set: { model.pick(choice, $0) })) {
                    ForEach(choice.choices, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .disabled(model.busy)
            } else {
                // A segmented control has no place for a third value: the unknown one is said in words.
                Text("unknown").foregroundStyle(.secondary).accessibilityLabel("\(choice.title): unknown")
            }
        }
    }
}
