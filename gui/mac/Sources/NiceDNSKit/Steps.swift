// The installer's step lines (docs/cli-contract.md), read as
// gui/core/src/steps.rs reads them:
//   ▸ Step 1/4 prepare: Prepare the new images
//   ▸ Step rollback: Put the earlier stack back
import Foundation

public struct Step: Equatable {
    /// Its place, from 1; nil for a step outside the count (`rollback`).
    public var number: UInt32?
    public var total: UInt32?
    public var id: String
    public var title: String

    public init(number: UInt32?, total: UInt32?, id: String, title: String) {
        self.number = number
        self.total = total
        self.id = id
        self.title = title
    }

    /// The step `line` announces; nil for every other line of the output.
    public static func parse(_ line: String) -> Step? {
        let lead = "▸ Step "
        guard line.hasPrefix(lead) else { return nil }
        let rest = String(line.dropFirst(lead.count))
        guard let colon = rest.range(of: ": ") else { return nil }
        let title = String(rest[colon.upperBound...])
        var id = String(rest[..<colon.lowerBound])
        var place: String?
        if let space = id.firstIndex(of: " ") {
            place = String(id[..<space])
            id = String(id[id.index(after: space)...])
        }
        guard !title.isEmpty, !id.isEmpty, id.utf8.allSatisfy({ (97...122).contains($0) || $0 == 45 }) else { return nil }
        guard let p = place else { return Step(number: nil, total: nil, id: id, title: title) }
        let parts = p.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let n = UInt32(parts[0]), let of = UInt32(parts[1]), n >= 1, n <= of else { return nil }
        return Step(number: n, total: of, id: id, title: title)
    }
}

/// The steps an install names (docs/cli-contract.md), so that the ones to come
/// can be shown before it reaches them.
private let installTitles = ["Prepare the new images", "Replace the running stack", "Wait for Tor to connect", "Confirm that DNS answers"]

/// How far an action has come, from the steps it announced.
public struct Progress: Equatable {
    /// The title of every step so far known; empty until one is announced.
    public private(set) var titles: [String] = []
    /// The current one, from 1.
    public private(set) var at = 0
    /// The step that puts the earlier stack back, once it began.
    public private(set) var rollback: String?

    public init() {}

    public mutating func enter(_ s: Step) {
        guard let n = s.number, let total = s.total else {
            rollback = s.title
            return
        }
        let of = min(Int(total), 20)
        if titles.count != of {
            titles = of == installTitles.count ? installTitles : Array(repeating: "…", count: of)
        }
        guard n >= 1, n <= of else { return }
        titles[Int(n) - 1] = s.title
        at = Int(n)
    }

    /// The current step's place, how many there are, and its title.
    public var current: (n: Int, of: Int, title: String)? {
        at > 0 ? (at, titles.count, titles[at - 1]) : nil
    }

    /// "It stopped in step 3 of 4: Wait for Tor to connect."
    public var stopped: String? {
        current.map { "It stopped in step \($0.n) of \($0.of): \($0.title)." }
    }

    /// The list as drawn; `failed` once the action has ended badly.
    public func rows(failed: Bool) -> [StepRow] {
        var out = titles.enumerated().map { i, t -> StepRow in
            let sign: StepSign = i + 1 < at ? .done : i + 1 > at ? .todo : failed || rollback != nil ? .failed : .now
            return StepRow(sign: sign, title: "\(i + 1). \(t)")
        }
        if let r = rollback { out.append(StepRow(sign: failed ? .ended : .now, title: r)) }
        return out
    }
}

/// How a step stands.
public enum StepSign: String {
    case done, now, todo, failed
    /// The rollback of an action that is over.
    case ended

    /// For the accessibility label: no sign rests on its picture.
    public var word: String {
        switch self {
        case .done: return "Done"
        case .now: return "Running"
        case .todo: return "To come"
        case .failed: return "Stopped here"
        case .ended: return "Tried"
        }
    }
}

public struct StepRow: Equatable {
    public var sign: StepSign
    public var title: String
}

/// Said under the steps of action `id` while it runs. A first install has no
/// earlier setup.
public func stepsNote(_ id: String) -> String {
    id == Placement.install ? "" : "If a step fails, your current setup comes back."
}
