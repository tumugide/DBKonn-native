import DBKonnCore
import Testing

@testable import DBKonnDrivers

@Suite("SQL Server address forms")
struct MSSQLAddressTests {
    @Test(
        "parses the forms SSMS and DataGrip accept",
        arguments: [
            ("db.example.com", MSSQLAddress.Parsed(host: "db.example.com", instance: nil, port: nil)),
            ("db,14330", MSSQLAddress.Parsed(host: "db", instance: nil, port: 14330)),
            ("db\\SQLEXPRESS", MSSQLAddress.Parsed(host: "db", instance: "SQLEXPRESS", port: nil)),
            ("tcp:db\\SQLEXPRESS,1500", MSSQLAddress.Parsed(host: "db", instance: "SQLEXPRESS", port: 1500)),
            (".\\SQLEXPRESS", MSSQLAddress.Parsed(host: "localhost", instance: "SQLEXPRESS", port: nil)),
            ("(local)", MSSQLAddress.Parsed(host: "localhost", instance: nil, port: nil)),
        ])
    func parse(raw: String, expected: MSSQLAddress.Parsed) {
        #expect(MSSQLAddress.parse(raw) == expected)
    }

    @Test("an explicit port wins over the configured one; plain hosts are untouched")
    func normalize() async throws {
        var config = ConnectionConfig(engine: .mssql, host: "db,14330", port: 1433)
        #expect(try await MSSQLAddress.normalize(config, tunneled: false).port == 14330)
        config.host = "db"
        let plain = try await MSSQLAddress.normalize(config, tunneled: false)
        #expect(plain.host == "db" && plain.port == 1433)
    }

    @Test("a named instance through an SSH tunnel asks for the port instead")
    func namedInstanceOverSSH() async {
        let config = ConnectionConfig(engine: .mssql, host: "db\\SQLEXPRESS")
        await #expect(throws: DBKonnError.self) { try await MSSQLAddress.normalize(config, tunneled: true) }
    }

    @Test("reads the instance's TCP port from a SQL Browser reply")
    func browserReply() {
        let reply = "ServerName;DB01;InstanceName;SQLEXPRESS;IsClustered;No;Version;16.0.1000.6;tcp;49712;;"
        #expect(SQLBrowser.parsePort(reply, instance: "sqlexpress") == 49712)
        #expect(SQLBrowser.parsePort("ServerName;DB01;InstanceName;OTHER;tcp;1;;", instance: "SQLEXPRESS") == nil)
    }
}
