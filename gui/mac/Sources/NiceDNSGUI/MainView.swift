// The one page: is my DNS protected right now? The headline, the card of the
// problem to fix first, the lookup path whose steps open their checks, the
// everyday controls, the last repair and the checks of no step.
import AppKit
import NiceDNSKit
import SwiftUI

struct MainView: View {
    @ObservedObject var model: AppModel
    let status: Status

    var body: some View {
        let b = pageBody(status, now: model.now)
        VStack(alignment: .leading, spacing: 18) {
            if b.differentVersion { UpdateBanner(model: model) }
            Headline(model: model, page: b)
            if let c = b.card { ProblemCardView(model: model, card: c) }
            if !status.unreadable.isEmpty { unreadable }
            PathCard(model: model, page: b)
            controls
            repairs(b)
            otherChecks(b)
        }
    }

    private var unreadable: some View {
        Card {
            VStack(alignment: .leading, spacing: 6) {
                Text("Some files could not be read").font(.system(size: 14, weight: .semibold))
                ForEach(Array(status.unreadable.enumerated()), id: \.offset) { _, u in
                    Label("\(u.group): \(u.reason)", systemImage: Tone.attention.symbol)
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.text(.attention))
                        .textSelection(.enabled)
                }
            }
            .padding(18)
        }
    }

    private var controls: some View {
        Card {
            ControlRow(title: "Tor bridges", subtitle: bridgesSubtitle(on: model.bridgesOn)) {
                Toggle("Tor bridges", isOn: Binding(get: { model.bridgesOn }, set: { model.setBridges($0) }))
                    .toggleStyle(.switch).labelsHidden().tint(Palette.switchOn)
                    .disabled(model.busy)
            }
            .help(bridgesTooltip(status, now: model.now))
            Divider()
            ControlRow(title: "Check and repair automatically", subtitle: autoChecksSubtitle(status, on: model.autoOn)) {
                Toggle("Check and repair automatically", isOn: Binding(get: { model.autoOn }, set: { model.setAuto($0) }))
                    .toggleStyle(.switch).labelsHidden().tint(Palette.switchOn)
                    .disabled(model.busy)
            }
            Divider()
            ControlRow(title: "Pi-hole admin", subtitle: adminSubtitle(status)) {
                HStack(spacing: 12) {
                    Button("Password file") { model.request(Placement.showPasswordPath) }
                        .buttonStyle(FlatButtonStyle()).disabled(model.busy)
                    Button { model.request(Placement.openAdmin) } label: {
                        Label("Open", systemImage: "arrow.up.right.square").labelStyle(TrailingIconLabelStyle())
                    }
                    .disabled(model.busy)
                    .accessibilityLabel("Open the Pi-hole admin page")
                }
            }
        }
    }

    /// The last repair; opened, the ones before it and the failures' button.
    private func repairs(_ b: PageBody) -> some View {
        ExpanderCard(model: model, key: "history", title: b.lastRepairTitle, subtitle: b.lastRepairText) {
            ForEach(Array(b.repairs.enumerated()), id: \.offset) { _, r in
                Divider()
                HStack {
                    Text(r.text).font(.system(size: 13))
                    Spacer(minLength: 12)
                    Text(r.ago).font(.system(size: 13)).foregroundStyle(.secondary).help(absoluteTime(r.epoch))
                }
                .padding(.horizontal, 18).padding(.vertical, 10)
            }
            Divider()
            ControlRow(title: "Recent failures", subtitle: "What failed, from the controller's record.") {
                Button("Show failures") { model.request(Placement.failures) }.disabled(model.busy)
            }
        }
    }

    /// The checks that belong to no step.
    @ViewBuilder private func otherChecks(_ b: PageBody) -> some View {
        let rows = b.checks(of: nil)
        if !rows.isEmpty {
            let bad = rows.filter { $0.tone != .ok }.count
            ExpanderCard(model: model, key: "other-checks", title: "Other checks",
                         subtitle: bad == 0 ? "\(rows.count) passing" : bad == 1 ? "1 needs attention" : "\(bad) need attention",
                         startsOpen: bad > 0 && !b.level.oldResults) {
                ForEach(rows, id: \.id) { r in
                    Divider()
                    CheckRowView(row: r, old: b.level.oldResults)
                }
            }
        }
    }
}

/// The branch has a different version. The one place to install it.
struct UpdateBanner: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.circle").font(.system(size: 17)).foregroundStyle(Palette.icon(.ok)).accessibilityHidden(true)
            Text("A different version is available").font(.system(size: 14, weight: .medium))
            Spacer(minLength: 12)
            Button("Install…") { model.request(Placement.update) }.disabled(model.busy)
        }
        .padding(.horizontal, 18).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Palette.tint(.ok)))
        .accessibilityElement(children: .contain)
    }
}

/// Is DNS protected? With the Run checks button, the one place of `health-run`.
struct Headline: View {
    @ObservedObject var model: AppModel
    let page: PageBody

    var body: some View {
        let h = page.header
        HStack(alignment: .center, spacing: 18) {
            ZStack {
                Circle().fill(Palette.tint(h.level.tone))
                Image(systemName: h.level.heroSymbol)
                    .font(.system(size: 28, weight: .regular))
                    .foregroundStyle(Palette.icon(h.level.tone))
            }
            .frame(width: 56, height: 56)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(h.title).font(.system(size: 26, weight: .bold)).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if !h.subtitle.isEmpty {
                    Text(h.subtitle).font(.system(size: 14)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            if page.runChecks {
                Button("Run checks") { model.request(Placement.healthRun) }.disabled(model.busy)
            }
        }
    }
}

/// "How a lookup travels": five steps joined by lines. A step pressed shows
/// its checks in place of the footer; pressed again, the footer is back.
struct PathCard: View {
    @ObservedObject var model: AppModel
    let page: PageBody

    var body: some View {
        let old = page.level.oldResults
        Card {
            HStack(alignment: .top, spacing: 0) {
                ForEach(Array(page.path.nodes.enumerated()), id: \.offset) { i, n in
                    if i > 0 {
                        HLine()
                            .stroke(Palette.nodeBorder(n.tone), style: StrokeStyle(lineWidth: 2, dash: n.dashedIn ? [5, 4] : []))
                            .frame(maxWidth: .infinity, minHeight: 2, maxHeight: 2)
                            .padding(.top, 29)
                            .accessibilityHidden(true)
                    }
                    let open = model.step == n.id
                    Button { model.step = open ? nil : n.id } label: { PathNodeView(node: n) }
                        .buttonStyle(NodeButtonStyle(open: open))
                        .help("Show the checks of this step")
                        .accessibilityLabel(n.spoken)
                        .accessibilityValue(open ? "expanded" : "collapsed")
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 12)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(page.path.sentence)
            Divider()
            if let step = model.step {
                let rows = page.checks(of: step)
                if rows.isEmpty {
                    Text("No check of this step has run yet.").font(.system(size: 13)).foregroundStyle(.secondary)
                        .padding(.horizontal, 18).padding(.vertical, 12)
                }
                ForEach(Array(rows.enumerated()), id: \.element.id) { i, r in
                    if i > 0 { Divider() }
                    CheckRowView(row: r, old: old)
                }
            } else {
                Text(page.path.footer).font(.system(size: 13)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 18).padding(.vertical, 12)
                    .opacity(old ? 0.5 : 1)
            }
        }
    }
}

struct HLine: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.midY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return p
    }
}

/// One step of the path: its circle, its name and what it does or how it fails.
struct PathNodeView: View {
    let node: PathNode
    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Circle().fill(Palette.nodeFill(node.tone))
                Circle().strokeBorder(Palette.nodeBorder(node.tone), lineWidth: 2)
                Image(systemName: node.id.symbol)
                    .symbolRenderingMode(.monochrome)
                    .font(.system(size: 19))
                    .foregroundStyle(Palette.icon(node.tone))
            }
            .frame(width: 44, height: 44)
            Text(node.label).font(.system(size: 13, weight: .semibold))
            Text(node.caption)
                .font(.system(size: 12, weight: node.captionChanged ? .semibold : .regular))
                .foregroundStyle(node.captionChanged ? Palette.text(node.tone) : Color.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 8)
        .frame(width: 108)
        .contentShape(RoundedRectangle(cornerRadius: 10))
    }
}

/// A step lights up under the pointer and stays lit while its checks are open.
struct NodeButtonStyle: ButtonStyle {
    let open: Bool
    @State private var hover = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(RoundedRectangle(cornerRadius: 10)
                .fill(Color.primary.opacity(open ? 0.10 : (hover || configuration.isPressed) ? 0.05 : 0)))
            .onHover { hover = $0 }
    }
}

/// One check: its sign, its name with the reason under it, and its state. The
/// raw record is its tooltip.
struct CheckRowView: View {
    let row: CheckRow
    /// Old results are dimmed; the headline says so in words.
    let old: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: row.tone.symbol)
                .font(.system(size: 15))
                .foregroundStyle(Palette.icon(row.tone))
                .frame(width: 20)
                .accessibilityLabel(row.tone == .ok ? "Working" : row.tone == .down ? "Not working" : "Needs attention")
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name).font(.system(size: 14))
                if !row.reason.isEmpty {
                    Text(row.reason).font(.system(size: 12)).foregroundStyle(.secondary)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            if row.inUse {
                Text("In use").font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.text(.ok))
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(Capsule().fill(Palette.tint(.ok)))
            }
            Text(row.state)
                .font(.system(size: 13, weight: row.tone == .ok ? .regular : .semibold))
                .foregroundStyle(row.tone == .ok ? Color.secondary : Palette.text(row.tone))
        }
        .padding(.horizontal, 18).padding(.vertical, 9)
        .opacity(old ? 0.5 : 1)
        .help("\(row.record)\n\(row.reason)")
    }
}

/// A card that opens under its title. It stays as the person left it while
/// the app runs.
struct ExpanderCard<Content: View>: View {
    @ObservedObject var model: AppModel
    let key: String
    let title: String
    let subtitle: String
    var startsOpen = false
    @ViewBuilder let content: Content

    var body: some View {
        let open = model.open[key] ?? startsOpen
        Card {
            Button { model.open[key] = !open } label: {
                ControlRow(title: title, subtitle: subtitle) {
                    Image(systemName: open ? "chevron.up" : "chevron.down")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(open ? "expanded" : "collapsed")
            if open { content }
        }
    }
}
