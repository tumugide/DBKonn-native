import DBKonnCore
import Testing
@testable import DBKonnUIModel

@Suite("Production hint")
struct ProductionHintTests {
    func detect(
        name: String = "", host: String? = nil, database: String? = nil,
        group: String? = nil, sshHost: String? = nil, engine: DbEngine = .postgres
    ) -> ProductionHint? {
        ProductionHint.detect(ConnectionConfig(
            name: name, engine: engine, host: host, database: database,
            ssh: sshHost.map { SshConfig(host: $0, username: "") }, group: group))
    }

    @Test(arguments: [
        ("prod", "prod"), ("Production", "Production"), ("PRD", "prd"), ("live", "live"),
        ("shop-prod", "prod"), ("shop_production_eu", "production"), ("prod01", "prod"),
        ("db2prod", "prod"), ("shopProd", "Prod"), ("prodDB", "prod"), ("DBProd", "Prod"),
        ("MyPRODServer", "PROD"), ("Shop (live)", "live"), ("db.prod.example.com", "prod"),
        ("products-prod", "prod"),
    ])
    func matchesWholeWordsInEveryField(text: String, word: String) {
        let hints = [
            detect(name: text), detect(host: text), detect(database: text),
            detect(group: text), detect(host: "10.0.0.5", sshHost: text),
        ]
        #expect(hints.map(\.?.field) == [.name, .host, .database, .group, .sshHost])
        for hint in hints { #expect(hint?.word.lowercased() == word.lowercased()) }
    }

    @Test(arguments: [
        "", "shop", "product", "products", "Product", "PRODUCTS", "reproduction", "delivery",
        "olive", "livestock", "alive", "liver", "prods", "produce", "product1", "10.0.0.5",
    ])
    func ignoresLookalikes(text: String) {
        #expect(detect(name: text, host: text, database: text, group: text, sshHost: text) == nil)
    }

    @Test(arguments: [
        "nonprod", "non-prod", "NonProd", "non_production", "preprod", "pre-prod", "PreProd",
        "pre.production", "not live", "staging", "stage", "dev", "test", "qa", "qa1", "uat",
        "sandbox", "local", "Local",
    ])
    func otherEnvironmentsWinFromAnyField(text: String) {
        #expect(detect(name: text) == nil)
        #expect(detect(name: text, host: "db.prod.example.com") == nil)
        #expect(detect(name: "prod", host: text) == nil)
        #expect(detect(host: "prod", database: text) == nil)
        #expect(detect(host: "prod", group: text) == nil)
        #expect(detect(host: "prod", sshHost: text) == nil)
    }

    /// Words that only contain an environment name must not suppress the hint.
    @Test(arguments: ["latest", "device", "stages", "locals", "prefix", "contest"])
    func lookalikesOfOtherEnvironmentsDoNotSuppress(text: String) {
        #expect(detect(name: text, host: "prod")?.field == .host)
    }

    @Test(arguments: ["localhost", "LOCALHOST", " localhost ", "127.0.0.1", "::1", "[::1]", #"localhost\SQLEXPRESS"#])
    func loopbackHostsAreNeverProduction(host: String) {
        #expect(detect(name: "Production", host: host, database: "prod") == nil)
    }

    @Test func sqliteIsNeverProduction() {
        #expect(detect(name: "Production", engine: .sqlite) == nil)
    }

    @Test(arguments: [DbEngine.postgres, .mysql, .mssql])
    func everyServerEngineIsChecked(engine: DbEngine) {
        #expect(detect(name: "prod", engine: engine) != nil)
    }

    @Test func addressesAreReportedBeforeLabels() {
        #expect(detect(name: "prod", host: "live", database: "prd", group: "prod", sshHost: "prod")?.field == .host)
        #expect(detect(name: "prod", database: "prd", group: "prod")?.field == .database)
        #expect(detect(name: "prod", group: "prod", sshHost: "prod")?.field == .sshHost)
        #expect(detect(name: "prod", group: "prod")?.field == .name)
    }

    @Test func messageSaysWhy() {
        #expect(detect(host: "db.prod.example.com")?.message
            == "This looks like a production database (\"prod\" in the host).")
        #expect(detect(name: "Shop Live")?.message
            == "This looks like a production database (\"Live\" in the connection name).")
    }

    @Test func detectsFromAPastedURL() throws {
        let config = try ConnectionConfig(url: "postgres://u:p@db-prod-1.example.com:5432/shop")
        #expect(ProductionHint.detect(config)?.field == .host)
    }

    @Test func splitsWords() {
        #expect(ProductionHint.words(in: "myShop-DBProd2_eu") == ["my", "Shop", "DB", "Prod", "eu"])
        #expect(ProductionHint.words(in: "127.0.0.1").isEmpty)
    }

    @Test("localhost through a tunnel is judged by the SSH host", arguments: ["localhost", "127.0.0.1", "::1"])
    func tunnel(host: String) {
        #expect(detect(host: host, sshHost: "prod-bastion.example.com")?.field == .sshHost)
        #expect(detect(host: host, sshHost: "staging.example.com") == nil)
        #expect(detect(name: "prod", host: host) == nil)
    }
}
