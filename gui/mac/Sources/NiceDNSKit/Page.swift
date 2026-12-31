// What the window's one page says, as data: the headline, the problem card,
// the lookup path with the checks of each step, and the last repair. The
// menu-bar panel says the same. gui/linux/src/page.rs says the same words on
// Linux. AppKit-free, so KitCheck tests it.
import Foundation

/// The problem card: `problem`, and the words of its button.
public struct ProblemCard: Equatable {
    /// DNS does not work, as against what needs attention while it does.
    public var down: Bool
    /// nil when the headline already says it.
    public var title: String?
    public var meaning: String
    /// The repair under way, with the time since it started.
    public var repair: String?
    public var fix: Fix?
}

/// The card's one button. It is a shortcut: the action has its place elsewhere.
public struct Fix: Equatable {
    /// A row of gui/share/actions.tsv.
    public var id: String
    public var button: String
    /// Beside the button: when to press it.
    public var lead: String

    public init(id: String, button: String, lead: String) {
        self.id = id
        self.button = button
        self.lead = lead
    }
}

/// One check, under its step of the lookup path or, with none, in the last group.
public struct CheckRow: Equatable {
    public var id: String
    public var name: String
    public var step: PathNodeID?
    public var tone: Tone
    /// At the end of the row: "Not running", "Failing", "Not checked",
    /// "Passing" or a value ("1.9 s").
    public var state: String
    public var reason: String
    /// The selected route.
    public var inUse: Bool
    /// `{id} · {verdict} · {ms} ms`.
    public var record: String
}

/// What the page of an installed stack draws.
public struct PageBody: Equatable {
    public var level: Level
    public var header: Hero
    /// The headline has the Run checks button. It gives way to a card with a
    /// button of its own.
    public var runChecks: Bool
    public var card: ProblemCard?
    public var path: LookupPath
    /// Every check, failing ones first.
    public var checks: [CheckRow]
    /// The step the problem is about: it opens by itself.
    public var problemStep: PathNodeID?
    /// The newest repair: "Last repair 1 h ago" and what it was.
    public var lastRepairTitle: String
    public var lastRepairText: String
    public var repairs: [RepairRow]
    /// The banner: the branch has a different version.
    public var differentVersion = false

    /// The checks a step opens; those of no step with nil.
    public func checks(of step: PathNodeID?) -> [CheckRow] {
        checks.filter { $0.step == step }
    }
}

public func pageBody(_ s: Status, now: UInt64) -> PageBody {
    let header = hero(s, now: now)
    let p = problem(s, now: now)
    let card = p.map { p in
        ProblemCard(down: p.down, title: p.title == header.title ? nil : p.title, meaning: p.meaning,
                    repair: p.repair?.line(now: now), fix: p.fix.map { fix($0, repairing: p.repair != nil) })
    }
    let repairs = repairRows(s, now: now)
    let last = repairs.first
    return PageBody(level: header.level, header: header, runChecks: card?.fix == nil, card: card,
                    path: lookupPath(s), checks: checkRows(s), problemStep: p?.step,
                    lastRepairTitle: last.map { $0.epoch == nil ? "Last repair" : "Last repair \($0.ago)" } ?? "No repairs yet",
                    lastRepairText: last?.text ?? "nice-dns has not had to repair anything.", repairs: repairs, differentVersion: s.update.result == .available)
}

/// The card's button for the fixing action `id`. While a repair runs it is
/// what to do when that does not help.
func fix(_ id: String, repairing: Bool) -> Fix {
    switch id {
    case "restart":
        return Fix(id: id, button: "Restart everything",
                   lead: repairing ? "If it does not come back, restart everything." : "To fix it, restart everything.")
    case "reinstall":
        return Fix(id: id, button: "Reinstall…",
                   lead: repairing ? "If it does not come back, reinstall nice-dns." : "To fix it, reinstall nice-dns.")
    case "health-run": return Fix(id: id, button: "Run checks", lead: "For a fresh result, run the checks.")
    case "health-start": return Fix(id: id, button: "Turn on", lead: "To fix it, turn the checks on.")
    case "open-admin": return Fix(id: id, button: "Open Pi-hole admin", lead: "To fix it, look at Pi-hole's blocklists.")
    default: return Fix(id: id, button: Actions.lookup(id)?.label ?? id, lead: "")
    }
}

/// The order of the check table's groups.
private let groupOrder = ["this-computer", "services", "routes", "other"]

/// Every check: the failing ones first, then those that gave no answer.
func checkRows(_ s: Status) -> [CheckRow] {
    let known = groupOrder.flatMap { g in s.obs.filter { Checks.resolve($0.name).group == g } }
    // A group this version does not know is not dropped either.
    let obs = known + s.obs.filter { !groupOrder.contains(Checks.resolve($0.name).group) }
    let failing = obs.filter { $0.verdict == "unhealthy" }
    let healthy = obs.filter { $0.verdict == "healthy" }
    let unclear = obs.filter { $0.verdict != "unhealthy" && $0.verdict != "healthy" }
    return (failing + unclear + healthy).map { o in
        let info = Checks.resolve(o.name)
        return CheckRow(id: o.name, name: info.name, step: PathNodeID(rawValue: info.pathNode), tone: tone(Checks.state(of: o)),
                        state: checkState(o, info), reason: o.reason, inUse: o.name == s.route.map { "route:\($0.id)" },
                        record: ([o.name, o.verdict] + (o.ms.map { ["\($0) ms"] } ?? [])).joined(separator: " · "))
    }
}

private func checkState(_ o: Obs, _ info: CheckInfo) -> String {
    switch o.verdict {
    case "unhealthy":
        // A container that runs but fails its own test says so.
        return o.name.hasPrefix("container:") && !o.reason.hasPrefix("unhealthy:") ? "Not running" : "Failing"
    case "healthy":
        if info.group == "routes", let ms = o.ms { return String(format: "%.1f s", Double(ms) / 1000) }
        if o.name == "runtime", o.reason.hasPrefix("running:") {
            let n = o.reason.dropFirst("running:".count).split(separator: " ").count
            if n > 0 { return "\(n) running" }
        }
        return "Passing"
    default:
        return "Not checked"
    }
}

/// The step that is open after a status read: a new problem opens its own, a
/// problem that is gone closes it, and else the person's choice stays.
public func openStep(_ open: PathNodeID?, was old: PathNodeID?, is problem: PathNodeID?) -> PathNodeID? {
    if problem == old { return open }
    if let p = problem { return p }
    return open == old ? nil : open
}
