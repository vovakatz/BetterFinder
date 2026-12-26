import Foundation

nonisolated extension Int {
    /// Such as "1 item" or "3 items".
    var itemCount: String { self == 1 ? "1 item" : "\(formatted()) items" }
}

nonisolated extension [String] {
    /// Names for a sentence, such as “a”, “b”, “c” and 2 more.
    var quotedList: String {
        let quoted = map { "“\($0)”" }
        if count > 3 { return quoted.prefix(3).joined(separator: ", ") + " and \((count - 3).formatted()) more" }
        guard let last = quoted.last, count > 1 else { return quoted.first ?? "" }
        return quoted.dropLast().joined(separator: ", ") + " and " + last
    }
}
