// What the window and the hooks share: the line said under an action's
// output, the menu-bar glyph, one action run streamed into a pane, and the
// one line `--check` prints. AppKit-free, so KitCheck tests it.
import Foundation

/// What the command prints when root work could not go ahead (lib/root.sh):
/// the authorisation was dismissed (126), or nothing could authorise it (127).
public let authorisationCancelled = "authorisation cancelled"
public let notAuthorised = "not authorised"

/// The one line said under an action's output. `update-check` answers 0 and
/// 10 as the contract does; `update` 11 as well (docs/cli-contract.md).
public func outcome(id: String, end: CommandEvent, lines: [String]) -> String {
    let saw = { (needle: String) in lines.contains { $0.contains(needle) } }
    switch end {
    case .exit(.code(let c)):
        if c == 126 || (c != 0 && saw(authorisationCancelled)) { return "\(authorisationCancelled) (exit \(c))" }
        if c == 127 || (c != 0 && saw(notAuthorised)) { return "\(notAuthorised) (exit \(c))" }
        switch (id, c) {
        case ("update-check", 0): return "up to date (exit 0)"
        case ("update-check", 10): return "a different version is available (exit 10)"
        case ("update-check", 1): return "unknown (exit 1)"
        case ("update", 11): return "installed, but the check afterwards did not say current (exit 11)"
        case (_, 0): return "finished (exit 0)"
        case _ where foundSomething(id: id, end: end): return "finished with a finding (exit 1)"
        default: return "failed (exit \(c))"
        }
    case .exit(.signal(let s)): return "stopped by signal \(s)"
    case .failed(let m): return "could not run: \(m)"
    case .line: return "still running"
    }
}

/// Checks that ran to their end and were not all clean: `nice-dns-health run`
/// exits 1 then. No success, but not unfinished either.
func foundSomething(id: String, end: CommandEvent) -> Bool {
    id == Placement.healthRun && end == .exit(.code(1))
}

/// Whether an action's end counts as success: exit 0, 10 for `update-check`
/// (a different version is available) and 11 for `update` (installed).
public func succeeded(id: String, end: CommandEvent) -> Bool {
    switch end {
    case .exit(.code(0)): return true
    case .exit(.code(10)): return id == "update-check"
    case .exit(.code(11)): return id == "update"
    default: return false
    }
}

/// `epoch` said as a time before `now`: "just now", "5 min ago", "3 h ago".
public func ago(_ epoch: UInt64, now: UInt64) -> String {
    if epoch > now { return "in the future" }
    let s = now - epoch
    switch s {
    case ..<60: return "just now"
    case ..<3600: return "\(s / 60) min ago"
    case ..<86_400: return "\(s / 3600) h ago"
    default: return "\(s / 86_400) days ago"
    }
}

/// The window a question is asked in: the one it came from.
public enum Surface {
    case window, settings
}

/// The question asked before an action runs, and the window it is asked in.
/// The two change together, so a question never moves to the other window.
public struct Asked<Question> {
    public private(set) var question: Question?
    private var surface = Surface.window

    public init() {}

    public mutating func ask(_ q: Question, in s: Surface) {
        question = q
        surface = s
    }

    /// Answered, dismissed, or overtaken by an action that started.
    public mutating func end() { question = nil }

    /// The window it was asked in is gone.
    public mutating func close(_ s: Surface) {
        if surface == s { question = nil }
    }

    /// The question `s` shows.
    public func shown(in s: Surface) -> Question? { surface == s ? question : nil }
}

/// What the menu-bar panel says of a status: the window's headline and its
/// problem card.
public struct PanelBody: Equatable {
    public var header: Hero
    public var card: ProblemCard?
    /// The panel's Run checks row: where the window's headline has the button.
    public var runChecks: Bool
    /// A row that leads to the window's banner.
    public var differentVersion: Bool

    /// A header alone: nothing is installed, or the status cannot be shown.
    public init(header: Hero) {
        self.header = header
        card = nil
        runChecks = false
        differentVersion = false
    }
}

public func panelBody(_ view: StatusView, now: UInt64) -> PanelBody {
    switch view {
    case .installed(let s), .unreadable(let s):
        let page = pageBody(s, now: now)
        var p = PanelBody(header: page.header)
        p.card = page.card
        p.runChecks = page.runChecks
        p.differentVersion = page.differentVersion
        return p
    case .error, .notInstalled:
        return PanelBody(header: hero(view, now: now))
    }
}

/// The menu-bar glyph's colour: a view of `Level` (the symbol is
/// `Level.menuSymbol`, so the state does not rest on colour alone).
public enum Glyph: String, Equatable {
    case grey, green, amber, red

    /// `Level.glyph` of the view: grey for not installed and waiting, amber
    /// for attention and stale, red for down and for a status that cannot be
    /// shown, green for ok.
    public static func of(_ view: StatusView) -> Glyph {
        Level.shown(view).glyph
    }
}

/// What a line of an action's pane is: the command line, a line of the
/// command's stdout or stderr, or the outcome said under them.
public enum PaneKind: Equatable {
    case command, stdout, stderr, outcome
}

/// One action, run as a subprocess and streamed into a pane: the command
/// line first, then its lines, then the outcome. The window and
/// `--run-action` both run actions through it.
public final class ActionRun {
    public let id: String
    public private(set) var paneLines: [String] = []
    /// What each `paneLines` entry is, so the drawer can colour it.
    public private(set) var paneKinds: [PaneKind] = []
    public private(set) var outputLines: [String] = []
    /// stdout's last line that says something: the action's answer
    /// (docs/cli-contract.md). stderr is read apart and can land after it.
    public private(set) var lastStdoutLine: String?
    public private(set) var end: CommandEvent?
    /// The steps the command announced on stdout.
    public private(set) var progress = Progress()
    private var running: RunningCommand?

    /// How many output lines are kept for `outcome`; the pane keeps all.
    static let keep = 400

    public init(id: String) { self.id = id }

    /// The argv for action `id`, its program found in `environment`. `nil`
    /// for an action that runs no command (handled in the app).
    public static func argv(_ id: String, choices: Choices?, environment: [String: String]) throws -> [String]? {
        try Actions.argv(id, choices: choices) { try CommandPaths.resolve($0, environment: environment) }
    }

    /// Start it. `onChange` is called on `queue` after every pane line, and
    /// once more with `end` set. A command that cannot be found or started
    /// ends at once with `.failed`.
    public func start(choices: Choices? = nil, environment: [String: String], queue: DispatchQueue,
                      onChange: @escaping (ActionRun) -> Void) {
        let label = Actions.lookup(id)?.label ?? id
        let argv: [String]
        do {
            guard let v = try ActionRun.argv(id, choices: choices, environment: environment) else {
                return finish(.failed("'\(id)' runs no command"), queue, onChange, later: true)
            }
            argv = v
        } catch {
            appendPane(label, .command)
            return finish(.failed("\(error)"), queue, onChange, later: true)
        }
        appendPane("$ " + argv.joined(separator: " "), .command)
        do {
            running = try CommandRunner.spawn(argv, environment: CommandPaths.childEnvironment(environment), queue: queue) { [self] ev in
                switch ev {
                case .line(let stream, let text):
                    guard end == nil else { return }
                    // A progress bar redraws with \r: keep the last state of the line.
                    let shown = text.split(separator: "\r", omittingEmptySubsequences: true).last.map(String.init) ?? ""
                    outputLines.append(shown)
                    if outputLines.count > ActionRun.keep { outputLines.removeFirst() }
                    if stream == .stdout, let s = Step.parse(shown) { progress.enter(s) }
                    if stream == .stdout && !shown.trimmingCharacters(in: .whitespaces).isEmpty { lastStdoutLine = shown }
                    appendPane(shown, stream == .stderr ? .stderr : .stdout)
                    onChange(self)
                default:
                    finish(ev, queue, onChange, later: false)
                }
            }
        } catch {
            finish(.failed("\(error)"), queue, onChange, later: true)
        }
    }

    public func terminate() { running?.terminate() }

    /// The line said under the output, once ended.
    public var said: String? { end.map { outcome(id: id, end: $0, lines: outputLines) } }

    /// The exit status `--run-action` gives: the command's, 128 + a signal,
    /// 1 when it could not run.
    public var exitStatus: Int32 {
        switch end {
        case .exit(.code(let c))?: return c
        case .exit(.signal(let s))?: return 128 + s
        default: return 1
        }
    }

    private func appendPane(_ text: String, _ kind: PaneKind) {
        paneLines.append(text)
        paneKinds.append(kind)
    }

    public var paneText: String { paneLines.map { $0 + "\n" }.joined() }

    /// `later`: called on the caller's thread before anything ran, so the
    /// end is delivered on `queue` like every other event.
    private func finish(_ ev: CommandEvent, _ queue: DispatchQueue, _ onChange: @escaping (ActionRun) -> Void, later: Bool) {
        let deliver = { [self] in
            guard end == nil else { return }
            end = ev
            appendPane(outcome(id: id, end: ev, lines: outputLines), .outcome)
            running = nil
            onChange(self)
        }
        if later { queue.async(execute: deliver) } else { deliver() }
    }
}

/// Run the status command once: the exit code `--check` gives and the one
/// line it prints.
public func statusCheck(environment env: [String: String]) -> (Int32, String) {
    let argv: [String]
    do {
        argv = try CommandPaths.statusArgv(environment: env)
    } catch let nf as CommandNotFound {
        return (1, "nice-dns command not found: looked for \(nf.path)")
    } catch {
        return (2, "nice-dns-gui: \(error)")
    }
    guard !argv.isEmpty else { return (2, "nice-dns-gui: the status command is empty") }
    let r: CommandRunner.Collected
    do {
        r = try CommandRunner.collect(argv, environment: CommandPaths.childEnvironment(env))
    } catch {
        return (2, "nice-dns-gui: cannot run \(argv[0]): \(error)")
    }
    let code: Int32?
    if case .code(let c)? = r.exit { code = c } else { code = nil }
    switch classify(exit: code, stdout: r.stdout.map { $0 + "\n" }.joined()) {
    case .installed(let s):
        return (0, "installed: generation \(s.install.generation ?? "unknown"); controller \(s.controller.verdict ?? "unknown"), \(s.controller.stale.map { "\($0)" } ?? "unknown")")
    case .notInstalled(let hint, let unreadable):
        var line = "not installed"
        if !unreadable.isEmpty { line += "; unreadable: " + unreadable.map { "\($0.group): \($0.reason)" }.joined(separator: "; ") }
        if let h = hint { line += "; install with: \(h)" }
        return (unreadable.isEmpty ? 1 : 2, line)
    case .unreadable(let s):
        return (2, "unreadable: " + s.unreadable.map { "\($0.group): \($0.reason)" }.joined(separator: "; "))
    case .error(let m):
        if let l = r.stderr.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            return (2, "error: \(m) (\(l.trimmingCharacters(in: .whitespaces)))")
        }
        return (2, "error: \(m)")
    }
}
