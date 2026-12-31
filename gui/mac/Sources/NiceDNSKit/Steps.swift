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
