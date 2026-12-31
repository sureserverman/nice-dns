// The pieces the page, Settings and the menu-bar panel share: the card and its
// rows, the problem card, the update row, the toast and the small helpers.
import AppKit
import NiceDNSKit
import SwiftUI

// MARK: Helpers

func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

/// The absolute time of an epoch, for a tooltip: relative times are what the views say.
func absoluteTime(_ epoch: UInt64?) -> String {
    guard let e = epoch else { return "" }
    let f = DateFormatter()
    f.dateStyle = .medium
    f.timeStyle = .medium
    return f.string(from: Date(timeIntervalSince1970: TimeInterval(e)))
}

extension Tone {
    /// The symbol that says the tone besides its colour.
    var symbol: String {
        switch self {
        case .ok: return "checkmark.circle"
        case .attention: return "exclamationmark.triangle"
        case .down: return "xmark.octagon"
        case .neutral: return "circle"
        }
    }
}

// MARK: Card

/// A rounded card on the window's background, hairline-stroked.
struct Card<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(Palette.card))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.hairline))
    }
}

/// The small caption over a card: "Stack", "Version", "Maintenance".
struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 6)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A row of a card: a title with a subtitle under it, and the controls at the end.
struct ControlRow<Trailing: View>: View {
    let title: String
    var subtitle: String?
    /// A commit named in the subtitle, drawn in monospace.
    var commit: String?
    @ViewBuilder let trailing: Trailing

    private var subtitleText: Text? {
        guard let s = subtitle else { return nil }
        if let c = commit, let r = s.range(of: c) {
            return Text(String(s[..<r.lowerBound])) + Text(c).font(.system(size: 12, design: .monospaced)) + Text(String(s[r.upperBound...]))
        }
        return Text(s)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14, weight: .medium))
                if let t = subtitleText {
                    t.font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            trailing
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 13)
    }
}

extension ControlRow where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil, commit: String? = nil) {
        self.init(title: title, subtitle: subtitle, commit: commit) { EmptyView() }
    }
}

/// A flat text button: primary text colour (the accent is for links).
struct FlatButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color.primary)
            .opacity(configuration.isPressed ? 0.6 : (enabled ? 1 : 0.4))
    }
}

struct TrailingIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) { configuration.title; configuration.icon }
    }
}

/// A button in the brand green: the one to press.
struct SuggestedButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Palette.onAccent)
            .padding(.horizontal, 12)
            .frame(minHeight: 28)
            .background(RoundedRectangle(cornerRadius: 8).fill(Palette.accent.opacity(configuration.isPressed ? 0.8 : 1)))
            .opacity(enabled ? 1 : 0.5)
    }
}

// MARK: The problem

/// What broke, what still works, the repair under way and one button. The
/// window and the menu-bar panel draw it.
struct ProblemCardView: View {
    @ObservedObject var model: AppModel
    let card: ProblemCard

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if let t = card.title {
                    Text(t).font(.system(size: 16, weight: .bold)).fixedSize(horizontal: false, vertical: true)
                }
                Text(card.meaning).font(.system(size: 14)).fixedSize(horizontal: false, vertical: true)
            }
            if let r = card.repair {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(r).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Palette.inset))
            }
            if let f = card.fix {
                HStack(spacing: 10) {
                    Text(f.lead).font(.system(size: 13)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button(f.button) { model.request(f.id) }
                        .buttonStyle(SuggestedButtonStyle()).fixedSize().disabled(model.busy)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Palette.card))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.nodeBorder(card.down ? .down : .attention)))
    }
}

// MARK: Update row

/// The update row.
struct UpdateRowView: View {
    @ObservedObject var model: AppModel
    let status: Status

    var body: some View {
        let t = updateRowText(status, now: model.now)
        ControlRow(title: t.title, subtitle: t.subtitle, commit: t.commit) {
            switch t.button {
            case .check:
                Button("Check now") { model.request(Placement.updateCheck, from: .settings) }.disabled(model.busy)
            case .install:
                Button("Install…") { model.request(Placement.update) }
                    .buttonStyle(SuggestedButtonStyle()).disabled(model.busy)
            }
        }
        .help(absoluteTime(status.update.checkedAt))
    }
}

// MARK: Toast

/// What has no output: "Another action is running", "Could not open {url}".
struct Toast: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if let n = model.notice {
            HStack(spacing: 10) {
                Text(n).font(.system(size: 13)).textSelection(.enabled)
                if let c = model.noticeCopy {
                    Button("Copy") { copyToPasteboard(c) }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 10).fill(.regularMaterial))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Palette.hairline))
            .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
            .padding(.bottom, 14)
            .padding(.horizontal, 20)
            .accessibilityAddTraits(.isStaticText)
        }
    }
}
