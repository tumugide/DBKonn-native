import DBKonnCore
import Foundation

/// Why a connection looks like production, so the editor can suggest turning
/// on ``ConnectionConfig/confirmWrites``. Only ever a suggestion.
///
/// Names are compared by whole word, split on punctuation, digits and case
/// changes: `shop-prod01` and `shopProd` match, `products` and `delivery` do not.
public struct ProductionHint: Equatable, Sendable {
    public enum Field: Equatable, Sendable, CaseIterable {
        case host, database, sshHost, name, group

        var phrase: String {
            switch self {
            case .host: "the host"
            case .database: "the database name"
            case .sshHost: "the SSH host"
            case .name: "the connection name"
            case .group: "the group"
            }
        }
    }

    /// The field that matched. When several do, the first in `Field` order:
    /// addresses say more than labels.
    public let field: Field
    /// The word that matched, as the user wrote it.
    public let word: String

    public var message: String {
        "This looks like a production database (\"\(word)\" in \(field.phrase))."
    }

    private static let productionWords: Set<String> = ["prod", "production", "prd", "live"]

    /// Any of these, in any field, means the connection is not production.
    private static let otherWords: Set<String> = [
        "nonprod", "nonproduction", "nonprd", "preprod", "preproduction", "preprd",
        "staging", "stage", "stg", "dev", "development", "test", "testing",
        "qa", "uat", "sandbox", "local", "localhost",
    ]

    /// Before a production word, these negate it: `non-prod`, `pre_production`.
    private static let negations: Set<String> = ["non", "not", "pre"]

    private static let loopbackHosts: Set<String> = ["localhost", "127.0.0.1", "::1", "[::1]"]

    /// `nil` when nothing suggests production, or anything suggests otherwise.
    public static func detect(_ config: ConnectionConfig) -> ProductionHint? {
        guard config.engine != .sqlite else { return nil }
        let host = config.host?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        // Through a tunnel, localhost is the far end's own address: it says
        // nothing about this Mac, and the SSH host tells what is there.
        let loopback = loopbackHosts.contains(host) || words(in: host).contains("localhost")
        if loopback, config.ssh == nil { return nil }

        var hint: ProductionHint?
        for field in Field.allCases where !(field == .host && loopback) {
            var previous = ""
            for word in words(in: value(of: field, in: config)) {
                let lowered = word.lowercased()
                if otherWords.contains(lowered) { return nil }
                if productionWords.contains(lowered) {
                    if negations.contains(previous) { return nil }
                    if hint == nil { hint = ProductionHint(field: field, word: word) }
                }
                previous = lowered
            }
        }
        return hint
    }

    private static func value(of field: Field, in config: ConnectionConfig) -> String {
        switch field {
        case .host: config.host ?? ""
        case .database: config.database ?? ""
        case .sshHost: config.ssh?.host ?? ""
        case .name: config.name
        case .group: config.group ?? ""
        }
    }

    /// Runs of letters, also split at `shopProd` and `DBProd` case changes.
    static func words(in text: String) -> [String] {
        let characters = Array(text)
        var words: [String] = []
        var current = ""
        for (i, character) in characters.enumerated() {
            guard character.isLetter else {
                if !current.isEmpty { words.append(current) }
                current = ""
                continue
            }
            if character.isUppercase, !current.isEmpty {
                let afterLowercase = !characters[i - 1].isUppercase
                let beforeLowercase = i + 1 < characters.count && characters[i + 1].isLowercase
                if afterLowercase || beforeLowercase {
                    words.append(current)
                    current = ""
                }
            }
            current.append(character)
        }
        if !current.isEmpty { words.append(current) }
        return words
    }
}
