import DBKonnCore
import Foundation
import Testing
@testable import DBKonnUIModel

@Suite("ConnectionGrouping")
struct ConnectionGroupingTests {
    func c(_ id: String, _ group: String? = nil) -> ConnectionConfig {
        ConnectionConfig(id: id, name: id, engine: .sqlite, group: group)
    }

    @Test func ungroupedFirstThenGroupsSorted() {
        let s = ConnectionGrouping.sections([c("a", "Work"), c("b"), c("c", "client"), c("d", "Work"), c("e", "  "), c("f", "WORK")])
        #expect(s.map(\.name) == [nil, "client", "Work"])
        #expect(s[0].connections.map(\.id) == ["b", "e"])
        #expect(s[2].connections.map(\.id) == ["a", "d", "f"])
        #expect(ConnectionGrouping.flattened([c("a", "Z"), c("b"), c("c", "A")]).map(\.id) == ["b", "c", "a"])
        #expect(ConnectionGrouping.groupNames([c("a", "Z"), c("b"), c("c", "A")]) == ["A", "Z"])
        #expect(ConnectionGrouping.sections([]).isEmpty)
    }

    @Test func groupRoundTrip() throws {
        var config = c("x")
        let plain = try JSONEncoder().encode(config)
        #expect(!String(decoding: plain, as: UTF8.self).contains("\"group\""))
        #expect(try JSONDecoder().decode(ConnectionConfig.self, from: plain).group == nil)
        config.group = "Staging"
        let data = try JSONEncoder().encode(config)
        #expect(String(decoding: data, as: UTF8.self).contains("\"group\":\"Staging\""))
        #expect(try JSONDecoder().decode(ConnectionConfig.self, from: data).group == "Staging")
    }
}
