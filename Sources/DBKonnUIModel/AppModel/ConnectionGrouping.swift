import DBKonnCore
import Foundation

/// Pure grouping and ordering of saved connections for the sidebar.
public enum ConnectionGrouping {
    public struct Section: Identifiable, Equatable, Sendable {
        /// `nil` for the ungrouped section.
        public var name: String?
        public var connections: [ConnectionConfig]
        public var id: String { name.map { "g:" + $0.lowercased() } ?? "ungrouped" }
    }

    /// Trimmed group name; blank becomes `nil`.
    public static func normalized(_ group: String?) -> String? {
        let t = group?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? nil : t
    }

    /// Ungrouped connections first, then groups sorted by name (case and
    /// diacritic insensitive). Names differing only in case share a section,
    /// titled by the first spelling seen. Order within a section is preserved.
    public static func sections(_ configs: [ConnectionConfig]) -> [Section] {
        var ungrouped: [ConnectionConfig] = []
        var byKey: [String: Section] = [:]
        for config in configs {
            guard let name = normalized(config.group) else {
                ungrouped.append(config)
                continue
            }
            let key = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            byKey[key, default: Section(name: name, connections: [])].connections.append(config)
        }
        let groups = byKey.values.sorted {
            let order = $0.name!.localizedStandardCompare($1.name!)
            return order == .orderedSame ? $0.name! < $1.name! : order == .orderedAscending
        }
        return (ungrouped.isEmpty ? [] : [Section(name: nil, connections: ungrouped)]) + groups
    }

    /// `config` moved into `group` (`nil` = ungrouped), or `nil` when it is
    /// already there (names compare as stored, after trimming).
    public static func moving(_ config: ConnectionConfig, to group: String?) -> ConnectionConfig? {
        let target = normalized(group)
        guard target != normalized(config.group) else { return nil }
        var updated = config
        updated.group = target
        return updated
    }

    /// Drag payload for a connection dragged onto a group header.
    public static let dragPrefix = "dbkonn-connection:"
    public static func dragPayload(for config: ConnectionConfig) -> String { dragPrefix + config.id }
    public static func connectionID(fromDragPayload payload: String) -> String? {
        payload.hasPrefix(dragPrefix) ? String(payload.dropFirst(dragPrefix.count)) : nil
    }

    /// Connections in sidebar order, for the compact avatar strip.
    public static func flattened(_ configs: [ConnectionConfig]) -> [ConnectionConfig] {
        sections(configs).flatMap(\.connections)
    }

    /// Distinct existing group names, sorted, for suggestions.
    public static func groupNames(_ configs: [ConnectionConfig]) -> [String] {
        sections(configs).compactMap(\.name)
    }
}
