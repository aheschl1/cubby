import Foundation

/// The names a run has come across. A model that kept only half of a name in
/// its notes may well make up the other half, and sound sure of it.
struct Names {
    /// "Ada" -> "Lovelace", "Palmer": what followed it.
    private var after: [String: Set<String>] = [:]
    private var lowercase: Set<Substring> = [], uppercase: Set<Substring> = []

    /// Runs of words that follow each other with nothing but a space between.
    private static func pairs(_ text: String) -> [(first: String, second: String)] {
        let words = text.split(whereSeparator: \.isWhitespace)
        return zip(words, words.dropFirst()).compactMap { first, second in
            // A comma or a stop after the first ends the name, and so does a sign before the second.
            guard first.last?.isLetter == true, second.first?.isUppercase == true else { return nil }
            let first = first.drop { !$0.isLetter }
            var second = second.prefix { $0.isLetter || "-'’".contains($0) }
            // In quotes, or of a person: "Ada Park's".
            if second.hasSuffix("'s") || second.hasSuffix("’s") { second = second.dropLast(2) }
            while second.last?.isLetter == false { second.removeLast() }
            guard first.first?.isUppercase == true, first.count > 1, second.count > 1 else { return nil }
            return (String(first), String(second))
        }
    }

    mutating func learn(_ text: String) {
        for pair in Self.pairs(text) { after[pair.first, default: []].insert(pair.second) }
        for word in text.split(whereSeparator: { !$0.isLetter }) {
            if word.first?.isLowercase == true { lowercase.insert(word) } else { uppercase.insert(word) }
        }
    }

    mutating func learn(_ screen: Screen) {
        learn(screen.title)
        for element in screen.elements {
            learn(element.node?.fullText ?? element.label)
            if let value = element.node?.value { learn(value) }
        }
    }

    /// The first name in `text` that was seen only with another second half,
    /// and what was seen.
    func mixedUp(in text: String) -> (said: String, seen: [String])? {
        for pair in Self.pairs(text) {
            // Only the first half was ever seen, so the second is made up.
            if after[pair.first] == nil, uppercase.contains(Substring(pair.first)), !lowercase.contains(Substring(pair.first.lowercased())),
                !uppercase.contains(Substring(pair.second)), !lowercase.contains(Substring(pair.second.lowercased())) {
                return ("\(pair.first) \(pair.second)", [pair.first])
            }
            // "The" or "New" goes with anything.
            guard let known = after[pair.first], !known.contains(pair.second), known.count <= 5,
                // "Dear Ada": the second is a first name itself.
                after[pair.second] == nil,
                !lowercase.contains(Substring(pair.first.lowercased())) else { continue }
            return ("\(pair.first) \(pair.second)", known.sorted().map { "\(pair.first) \($0)" })
        }
        return nil
    }
}
