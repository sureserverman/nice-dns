// The problem card (ARCH-03): what broke, what it means, the repair in
// progress and the action that fixes it. A pure function of the status and the
// clock. gui/core/src/problem.rs says the same words;
// gui/share/fixtures/problems.tsv holds both to them.
import Foundation

/// A repair the controller has asked for and not yet seen working.
public struct Underway: Equatable {
    /// "nice-dns is restarting it now."
    public var text: String
    /// When it was asked for.
    public var since: UInt64

    /// The text with the time since the start.
    public func line(now: UInt64) -> String {
        "\(text) Started \(elapsedText(now > since ? Int(now - since) : 0)) ago."
    }
}

public struct Problem: Equatable {
    /// It stops DNS on this computer, as against what needs attention while
    /// DNS works. `Level.of` cannot tell: it reads each check by itself.
    public var down = false
    public var title: String
    /// What no longer works and what still does.
    public var meaning: String
    public var repair: Underway?
    /// The action (gui/share/actions.tsv) that fixes it.
    public var fix: String?
    /// The step of the lookup path it is about.
    public var step: PathNodeID?

    init(_ title: String, _ meaning: String, fix: String? = nil, step: PathNodeID? = nil) {
        self.title = title
        self.meaning = meaning
        self.fix = fix
        self.step = step
    }

    init(_ d: CheckInfo) {
        self.init(d.headline, d.meaning, fix: d.fix, step: PathNodeID(rawValue: d.pathNode))
    }
}

/// The controller calls a repair failed 600 s after its acknowledgement. An
/// older request without an end was cut off, and nobody is working on it.
private let repairMaxSeconds: UInt64 = 900

private let legacyRoute = "route:cloudflare-legacy"

/// The one problem to show first, or nil when all is well, when nothing has
/// been checked yet, when nothing is installed and while a change runs (the
/// last results are from before it).
public func problem(_ s: Status, now: UInt64) -> Problem? {
    if s.install.installed == false || s.controller.held != nil { return nil }
    switch s.controller.stale {
    case .never?: return nil
    // Old results: no fault and no repair can be read from them.
    case .seconds?, .future?: return overdue(s)
    case .no?, nil: break
    }
    if var p = fault(s) {
        p.down = true
        p.repair = underway(s, now: now, about: p.step)
        return p
    }
    guard var p = complaint(s) else { return nil }
    p.repair = underway(s, now: now, about: nil)
    return p
}

private func overdue(_ s: Status) -> Problem {
    if s.controller.schedule == "stopped" {
        return Problem("Automatic checks are off",
                       "Nothing is checked or repaired until they are on again, but DNS goes on as before.", fix: "health-start")
    }
    return Problem("Automatic checks are overdue",
                   "What is shown comes from the last check, and DNS may have changed since then.", fix: "health-run")
}

private extension Status {
    func row(_ id: String) -> Obs? { obs.first { $0.name == id } }
    func unhealthy(_ id: String) -> Bool { row(id)?.verdict == "unhealthy" }
    var routes: [Obs] { obs.filter { $0.name.hasPrefix("route:") } }
}

/// Neither healthy nor unhealthy.
private func unclear(_ o: Obs) -> Bool { o.verdict != "healthy" && o.verdict != "unhealthy" }

/// Runs, but fails its own health test (lib/health.sh, `container:*`).
private func runsUnwell(_ o: Obs) -> Bool { o.reason.hasPrefix("unhealthy:") }

/// The rows of the check table that name one check.
private var listed: [CheckInfo] { Checks.all.filter { $0.id != Checks.other } }

/// The containers that do not run: those that say so, and those the runtime
/// reports missing ("containers-missing: a b (running: c)").
private func stopped(_ s: Status) -> [CheckInfo] {
    var missing: [String] = []
    let lead = "containers-missing: "
    if let o = s.row("runtime"), o.verdict == "unhealthy", o.reason.hasPrefix(lead) {
        let names = o.reason.dropFirst(lead.count).description.components(separatedBy: " (running")[0]
        missing = names.split(separator: " ").map(String.init)
    }
    return listed.filter { d in
        guard d.id.hasPrefix("container:") else { return false }
        if missing.contains(String(d.id.dropFirst("container:".count))) { return true }
        return s.row(d.id).map { $0.verdict == "unhealthy" && !runsUnwell($0) } ?? false
    }
}

/// No route nice-dns can use answers. The legacy one is never selected
/// (DEC-005), so it alone is no help once lookups fail.
private func noRoute(_ s: Status) -> Bool {
    let all = s.routes
    if !all.isEmpty && all.allSatisfy({ $0.verdict == "unhealthy" }) { return true }
    let usable = all.filter { $0.name != legacyRoute }
    return Level.of(s) == .down && !usable.isEmpty && usable.allSatisfy { $0.verdict == "unhealthy" }
}

/// A container that runs but fails its own health test while the lookups that
/// pass through it are answered. The proxy's test asks the legacy route alone.
private func unwellButServing(_ s: Status, _ o: Obs) -> Bool {
    guard o.verdict == "unhealthy", runsUnwell(o) else { return false }
    switch o.name {
    case "container:pi-hole": return s.row("local-service")?.verdict == "healthy"
    case "container:unbound": return s.row("unbound")?.verdict == "healthy"
    case "container:tor-socat", "container:tor-haproxy": return usableRoute(s)
    default: return false
    }
}

private func usableRoute(_ s: Status) -> Bool {
    s.routes.contains { $0.name != legacyRoute && $0.verdict == "healthy" }
}

/// The route in use fails and another one answers: the controller moves to it.
private func selectedRouteFails(_ s: Status) -> Problem? {
    guard let id = s.route.map({ "route:" + $0.id }), let d = Checks.info(id), s.unhealthy(id), usableRoute(s) else { return nil }
    return Problem(d.headline,
                   "New websites may not load until nice-dns moves to another route, but Pi-hole still answers names it remembers.",
                   fix: d.fix, step: PathNodeID(rawValue: d.pathNode))
}

/// What stops DNS on this computer, the cause before what follows from it.
private func fault(_ s: Status) -> Problem? {
    if s.unhealthy("dns-owner") { return Problem(Checks.resolve("dns-owner")) }
    let gone = stopped(s)
    let someRun = s.obs.contains { $0.name.hasPrefix("container:") && $0.verdict == "healthy" }
    if someRun, let d = gone.first { return Problem(d) }
    if s.unhealthy("runtime") { return Problem(Checks.resolve("runtime")) }
    if let d = gone.first { return Problem(d) }
    // Unbound asks through the route in use, so it fails with that route.
    if let o = s.row("unbound"), o.verdict == "unhealthy", o.reason.hasPrefix("route:"), !s.unhealthy("local-service"),
       let p = selectedRouteFails(s) {
        return p
    }
    // With no route, Unbound and the health tests of the containers fail too.
    let noRoute = noRoute(s)
    if !noRoute, let d = listed.first(where: { d in
        d.id.hasPrefix("container:") && s.row(d.id).map { $0.verdict == "unhealthy" && runsUnwell($0) && !unwellButServing(s, $0) } ?? false
    }) {
        var p = Problem(d)
        p.title = d.headline.replacingOccurrences(of: "is not running", with: "is not answering")
        return p
    }
    if let d = listed.first(where: { d in
        guard d.levelWhenUnhealthy == .down, let o = s.row(d.id), o.verdict == "unhealthy",
              !unwellButServing(s, o) else { return false }
        return !(noRoute && (runsUnwell(o) || o.reason.hasPrefix("route:")))
    }) {
        return Problem(d)
    }
    if noRoute {
        return Problem("No route through Tor is answering",
                       "New websites will not load until a route answers, but Pi-hole still answers names it remembers.",
                       fix: "restart", step: .resolver)
    }
    if let v = s.controller.verdict, v.hasPrefix("FAIL"), Level.verdictNames("chain-resolves", v) {
        return Problem("Lookups get no answer",
                       "New websites will not load, though each part of nice-dns answers by itself.", fix: "restart")
    }
    return nil
}

/// What needs attention while DNS works: a failed check, then one that gave
/// no answer, then what no single check is to blame for.
private func complaint(_ s: Status) -> Problem? {
    // In the table's order, then the names it does not list.
    func first(_ wanted: (Obs) -> Bool) -> Obs? {
        listed.compactMap { s.row($0.id) }.first(where: wanted)
            ?? s.obs.first { Checks.info($0.name) == nil && wanted($0) }
    }
    if let o = first({ $0.verdict == "unhealthy" && !unwellButServing(s, $0) }) {
        if o.name.hasPrefix("route:"), let p = selectedRouteFails(s) { return p }
        var p = Problem(Checks.resolve(o.name))
        if o.name.hasPrefix("route:"), o.name != legacyRoute, !usableRoute(s) {
            p.meaning = "No other route is known to work, so new websites may not load."
        }
        return p
    }
    if let d = listed.first(where: { s.row($0.id).map { unwellButServing(s, $0) } ?? false }) {
        return Problem("\(d.name) fails its own health test",
                       "The lookups that pass through it are still answered, so DNS works.", step: PathNodeID(rawValue: d.pathNode))
    }
    if let o = first(unclear) {
        let d = Checks.resolve(o.name)
        return Problem("Could not check: \(d.name)", "The check gave no clear answer, so DNS may still work.",
                       fix: "health-run", step: PathNodeID(rawValue: d.pathNode))
    }
    if !s.unreadable.isEmpty {
        return Problem("Some files could not be read", "The status is incomplete, so DNS may still work.")
    }
    if s.controller.verdict != "OK" {
        return Problem("The last check was not clean", "No single check is to blame, so DNS may still work.", fix: "health-run")
    }
    return nil
}

/// The newest repair of the journal that was asked for and has no end yet.
/// `about` is the step that is down: a repair of that step is said as "it".
private func underway(_ s: Status, now: UInt64, about: PathNodeID?) -> Underway? {
    var open: [(target: String, since: UInt64)] = []
    for r in s.recent {
        let at = open.firstIndex { $0.target == r.target }
        switch r.result {
        case "requested", "acknowledged":
            guard let e = r.epoch else { break }
            if let i = at {
                if r.result == "requested" { open[i].since = e }
            } else {
                // Its request may have left the five rows `status` shows.
                open.append((r.target, e))
            }
        default:
            if let i = at { open.remove(at: i) }
        }
    }
    // The last of the newest, as Rust's max_by_key picks it.
    var newest: (target: String, since: UInt64)?
    for r in open where now < r.since || now - r.since <= repairMaxSeconds {
        if newest == nil || r.since >= newest!.since { newest = r }
    }
    guard let r = newest, let text = repairText(s, r.target, about: about) else { return nil }
    return Underway(text: text, since: r.since)
}

private func repairText(_ s: Status, _ target: String, about: PathNodeID?) -> String? {
    if target.hasPrefix("route:") {
        return "nice-dns is moving to the \(routeName(String(target.dropFirst("route:".count)))) route now."
    }
    let steps: [String: PathNodeID] = ["pi-hole": .pihole, "unbound": .unbound, "tor": .tor, "service": .tor]
    let container = about == .pihole || about == .unbound || about == .tor
    if container, target == "runtime" || steps[target] == about { return "nice-dns is restarting it now." }
    switch target {
    case "runtime": return "nice-dns is starting the containers again."
    case "stack": return "nice-dns is restarting the whole stack now."
    // On macOS the proxy's service restart rebuilds the whole stack.
    case "service" where s.install.platform == "macos": return "nice-dns is restarting the whole stack now."
    case "tor", "service": return "nice-dns is restarting the Tor proxy now."
    case "pi-hole": return "nice-dns is restarting Pi-hole now."
    case "unbound": return "nice-dns is restarting Unbound now."
    default: return nil
    }
}
