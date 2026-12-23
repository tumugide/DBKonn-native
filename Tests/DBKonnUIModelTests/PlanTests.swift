import DBKonnCore
import Foundation
import Testing
@testable import DBKonnUIModel

@Suite("Explain request")
struct ExplainRequestTests {
    @Test func postgres() throws {
        let plain = try ExplainRequest.build(engine: .postgres, statement: "select 1;  ", analyze: false)
        #expect(plain.sql == "EXPLAIN (FORMAT JSON) select 1")
        #expect(!plain.executes)
        let analyze = try ExplainRequest.build(engine: .postgres, statement: "delete from t", analyze: true)
        #expect(analyze.sql == "EXPLAIN (ANALYZE, FORMAT JSON) delete from t")
        #expect(analyze.executes)
    }

    @Test func mysql() throws {
        #expect(try ExplainRequest.build(engine: .mysql, statement: "select 1", analyze: false).sql
            == "EXPLAIN FORMAT=JSON select 1")
        let a = try ExplainRequest.build(engine: .mysql, statement: "select 1", analyze: true)
        #expect(a.sql == "EXPLAIN ANALYZE select 1")
        #expect(a.format == .mysqlTree)
    }

    @Test func sqliteIgnoresAnalyze() throws {
        let r = try ExplainRequest.build(engine: .sqlite, statement: "select 1", analyze: true)
        #expect(r.sql == "EXPLAIN QUERY PLAN select 1")
        #expect(!r.executes)
    }

    @Test func mssqlShowplan() throws {
        let r = try ExplainRequest.build(engine: .mssql, statement: "select * from t;", analyze: true)
        #expect(r.sql == ExplainRequest.showplanMarker + "select * from t")
        #expect(r.format == .mssqlShowplanXML)
        #expect(!r.executes)
        #expect(ExplainRequest.supportsExplain(.mssql))
        #expect(!ExplainRequest.supportsAnalyze(.mssql))
    }

    @Test func rejectsEmptyAndAlreadyExplain() {
        #expect(throws: ExplainError.empty) { try ExplainRequest.build(engine: .postgres, statement: " ; ", analyze: false) }
        #expect(throws: ExplainError.alreadyExplain) {
            try ExplainRequest.build(engine: .postgres, statement: "-- hi\nEXPLAIN select 1", analyze: false)
        }
        // A table called explained_things is not an EXPLAIN.
        #expect(throws: Never.self) {
            try ExplainRequest.build(engine: .postgres, statement: "explainer_fn()", analyze: false)
        }
    }
}

@Suite("Query plan parsing")
struct PlanParserTests {
    static let pgAnalyze = """
    [{"Plan": {"Node Type": "Hash Join", "Join Type": "Inner", "Startup Cost": 10.0, "Total Cost": 120.5,
        "Plan Rows": 50, "Actual Rows": 48, "Actual Loops": 1, "Actual Startup Time": 1.0, "Actual Total Time": 9.0,
        "Hash Cond": "(o.user_id = u.id)",
        "Plans": [
          {"Node Type": "Seq Scan", "Parent Relationship": "Outer", "Relation Name": "orders", "Schema": "public",
           "Alias": "o", "Startup Cost": 0.0, "Total Cost": 100.0, "Plan Rows": 1000, "Actual Rows": 1000,
           "Actual Loops": 1, "Actual Total Time": 6.0, "Filter": "(total > 5)", "Rows Removed by Filter": 20},
          {"Node Type": "Hash", "Startup Cost": 5.0, "Total Cost": 5.0, "Plan Rows": 10, "Actual Rows": 10,
           "Actual Loops": 1, "Actual Total Time": 1.5,
           "Plans": [{"Node Type": "Index Scan", "Relation Name": "users", "Alias": "users", "Index Name": "users_pkey",
              "Startup Cost": 0.1, "Total Cost": 4.0, "Plan Rows": 10, "Actual Rows": 10, "Actual Loops": 1,
              "Actual Total Time": 1.0}]}
        ]},
      "Planning Time": 0.25, "Execution Time": 9.5}]
    """

    @Test func postgresTree() throws {
        let plan = try PlanParser.postgresJSON(Self.pgAnalyze, analyzed: true)
        #expect(plan.analyzed)
        #expect(plan.planningTimeMs == 0.25)
        #expect(plan.executionTimeMs == 9.5)
        #expect(plan.nodeCount == 4)
        #expect(plan.root.title == "Hash Join")
        #expect(plan.root.totalCost == 120.5)
        #expect(plan.root.details.contains(PlanDetail("Join Type", "Inner")))
        #expect(plan.root.details.first == PlanDetail("Join Type", "Inner"))
        let scan = plan.root.children[0]
        #expect(scan.relation == "public.orders o")
        #expect(scan.details.contains(PlanDetail("Filter", "(total > 5)")))
        #expect(scan.details.contains(PlanDetail("Rows Removed by Filter", "20")))
        #expect(plan.root.children[1].children[0].index == "users_pkey")
        #expect(plan.root.children[1].children[0].relation == "public.users" || plan.root.children[1].children[0].relation == "users")
        #expect(plan.rows.map(\.depth) == [0, 1, 1, 2])
        #expect(plan.rows.map(\.id) == [0, 1, 2, 3])
    }

    @Test func postgresHighlightsMostExpensiveByTime() throws {
        let plan = try PlanParser.postgresJSON(Self.pgAnalyze, analyzed: true)
        // Self time: join 9-(6+1.5)=1.5, scan 6, hash 1.5-1=0.5, index 1.
        let scan = plan.root.children[0]
        #expect(scan.selfTimeMs == 6)
        #expect(scan.heat == 1)
        #expect(scan.isHot)
        #expect(!plan.root.isHot)
        #expect(plan.hotspots.map(\.title) == ["Seq Scan"])
    }

    @Test func postgresCostOnlyHeat() throws {
        let json = """
        [{"Plan": {"Node Type": "Sort", "Total Cost": 200, "Startup Cost": 190, "Plan Rows": 5,
          "Plans": [{"Node Type": "Seq Scan", "Relation Name": "t", "Total Cost": 180, "Startup Cost": 0, "Plan Rows": 5}]}}]
        """
        let plan = try PlanParser.postgresJSON(json, analyzed: false)
        #expect(!plan.analyzed)
        #expect(plan.root.selfCost == 20)
        #expect(plan.root.children[0].selfCost == 180)
        #expect(plan.hotspots.map(\.title) == ["Seq Scan"])
        #expect(plan.root.children[0].heat == 1)
    }

    @Test func postgresAggregateStrategyInTitle() throws {
        let json = #"[{"Plan": {"Node Type": "Aggregate", "Strategy": "Hashed", "Total Cost": 1}}]"#
        #expect(try PlanParser.postgresJSON(json, analyzed: false).root.title == "Aggregate (Hashed)")
    }

    @Test func postgresRejectsGarbage() {
        #expect(throws: ExplainError.self) { try PlanParser.postgresJSON("not json", analyzed: false) }
        #expect(throws: ExplainError.self) { try PlanParser.postgresJSON("[]", analyzed: false) }
    }

    @Test func postgresFromQueryResultJSONCell() throws {
        let cell = RowValue.json(.array([.object(["Plan": .object(["Node Type": .string("Result"), "Total Cost": .double(0.01)])])]))
        let result = QueryResult(
            columns: [ColumnInfo(name: "QUERY PLAN", dataType: "json", nullable: false, isPrimaryKey: false)],
            rows: [[cell]], rowCount: 1)
        let plan = try PlanParser.parse(result, format: .postgresJSON, analyzed: false)
        #expect(plan.root.title == "Result")
        #expect(plan.raw.contains("\"Node Type\""))
    }

    static let mysqlJSON = """
    {"query_block": {"select_id": 1, "cost_info": {"query_cost": "12.40"},
      "ordering_operation": {"using_filesort": true,
        "nested_loop": [
          {"table": {"table_name": "u", "access_type": "ALL", "rows_examined_per_scan": 100,
                     "cost_info": {"read_cost": "10.00", "eval_cost": "10.00", "prefix_cost": "20.00"},
                     "attached_condition": "(`u`.`a` > 1)"}},
          {"table": {"table_name": "o", "access_type": "ref", "key": "idx_user", "rows_examined_per_scan": 2,
                     "cost_info": {"read_cost": "0.50", "eval_cost": "0.10", "prefix_cost": "30.60"},
                     "using_index": true}}
        ]}}}
    """

    @Test func mysqlJSONTree() throws {
        let plan = try PlanParser.mysqlJSON(Self.mysqlJSON)
        #expect(plan.root.title == "Query block #1")
        #expect(plan.root.totalCost == 12.40)
        let sort = plan.root.children[0]
        #expect(sort.title == "Sort (filesort)")
        let loop = sort.children[0]
        #expect(loop.title == "Nested loop")
        let (u, o) = (loop.children[0], loop.children[1])
        #expect(u.title == "Full table scan")
        #expect(u.relation == "u")
        #expect(u.estimatedRows == 100)
        #expect(u.warning != nil)
        #expect(u.details.contains(PlanDetail("Condition", "(`u`.`a` > 1)")))
        #expect(o.title == "Index lookup")
        #expect(o.index == "idx_user")
        #expect(o.details.contains(PlanDetail("Covering index", "yes")))
        #expect(u.selfCost == 20)
        #expect(plan.hotspots.map(\.relation) == ["u"])
    }

    @Test func mysqlSubqueriesAndUnion() throws {
        let json = """
        {"query_block": {"union_result": {"query_specifications": [
          {"query_block": {"select_id": 1, "table": {"table_name": "a", "access_type": "ALL"}}},
          {"query_block": {"select_id": 2, "message": "No tables used"}}]}}}
        """
        let plan = try PlanParser.mysqlJSON(json)
        let union = plan.root.children[0]
        #expect(union.title == "Union")
        #expect(union.children.count == 2)
        #expect(union.children[1].children[0].title == "No tables used")
    }

    static let mysqlTree = """
    -> Sort: o.total  (cost=5.1 rows=3) (actual time=0.040..0.041 rows=3 loops=1)
        -> Nested loop inner join  (cost=4.0 rows=3) (actual time=0.030..0.035 rows=3 loops=1)
            -> Filter: (u.a > 1)  (cost=1.1 rows=2) (actual time=0.010..0.012 rows=2 loops=1)
                -> Table scan on u  (cost=1.1 rows=4) (actual time=0.008..0.010 rows=4 loops=1)
            -> Index lookup on o using idx_user (user_id=u.id)  (cost=0.9 rows=2) (actual time=0.005..0.006 rows=2 loops=2)
    """

    @Test func mysqlAnalyzeTree() throws {
        let plan = try PlanParser.mysqlTree(Self.mysqlTree, analyzed: true)
        #expect(plan.nodeCount == 5)
        #expect(plan.rows.map(\.depth) == [0, 1, 2, 3, 2])
        #expect(plan.root.title == "Sort")
        #expect(plan.root.details == [PlanDetail("Condition", "o.total")])
        #expect(plan.root.totalCost == 5.1)
        #expect(plan.root.actualTimeMs == 0.041)
        let scan = plan.rows[3].node
        #expect(scan.title == "Table scan")
        #expect(scan.relation == "u")
        #expect(scan.warning != nil)
        #expect(scan.actualRows == 4)
        let lookup = plan.rows[4].node
        #expect(lookup.title == "Index lookup")
        #expect(lookup.relation == "o")
        #expect(lookup.index == "idx_user")
        #expect(lookup.loops == 2)
        #expect(lookup.details == [PlanDetail("Condition", "(user_id=u.id)")])
        #expect(plan.raw == Self.mysqlTree)
    }

    @Test func mysqlTreeRejectsText() {
        #expect(throws: ExplainError.self) { try PlanParser.mysqlTree("hello", analyzed: true) }
    }

    @Test func sqliteTree() throws {
        let plan = try PlanParser.sqlite(rows: [
            (2, 0, "SEARCH orders USING INDEX idx_user (user_id=?)"),
            (3, 0, "SCAN users"),
            (5, 3, "USE TEMP B-TREE FOR ORDER BY"),
            (6, 0, "SEARCH t USING INTEGER PRIMARY KEY (rowid=?)"),
        ])
        #expect(plan.root.title == "Query plan")
        #expect(plan.root.children.count == 3)
        let search = plan.root.children[0]
        #expect(search.title == "Search")
        #expect(search.relation == "orders")
        #expect(search.index == "idx_user")
        #expect(search.warning == nil)
        #expect(search.details == [PlanDetail("Condition", "(user_id=?)")])
        let scan = plan.root.children[1]
        #expect(scan.title == "Scan")
        #expect(scan.warning != nil)
        #expect(scan.children[0].title == "USE TEMP B-TREE FOR ORDER BY")
        #expect(plan.root.children[2].index == "rowid")
        #expect(plan.hotspots.isEmpty)
    }

    @Test func sqliteFromQueryResult() throws {
        let cols = ["id", "parent", "notused", "detail"].map {
            ColumnInfo(name: $0, dataType: "", nullable: true, isPrimaryKey: false)
        }
        let result = QueryResult(
            columns: cols, rows: [[.integer(2), .integer(0), .integer(0), .text("SCAN t")]], rowCount: 1)
        let plan = try PlanParser.parse(result, format: .sqliteQueryPlan, analyzed: false)
        #expect(plan.root.children[0].relation == "t")
        #expect(throws: ExplainError.self) { try PlanParser.sqlite(rows: []) }
    }
}


@Suite("SQL Server showplan parsing")
struct ShowplanParserTests {
    static let join = """
    <?xml version="1.0"?>
    <ShowPlanXML xmlns="http://schemas.microsoft.com/sqlserver/2004/07/showplan" Version="1.5" Build="16.0.1000.6">
     <BatchSequence><Batch><Statements>
      <StmtSimple StatementText="select * from a join b on a.id = b.a_id where b.x = 1" StatementSubTreeCost="1.5" StatementEstRows="40">
       <QueryPlan>
        <Warnings><PlanAffectingConvert ConvertIssue="Seek Plan" Expression="CONVERT_IMPLICIT(int,[b].[x],0)"/></Warnings>
        <MissingIndexes>
         <MissingIndexGroup Impact="87.5">
          <MissingIndex Database="[db]" Schema="[dbo]" Table="[b]">
           <ColumnGroup Usage="EQUALITY"><Column Name="[x]" ColumnId="2"/></ColumnGroup>
           <ColumnGroup Usage="INCLUDE"><Column Name="[a_id]" ColumnId="3"/></ColumnGroup>
          </MissingIndex>
         </MissingIndexGroup>
        </MissingIndexes>
        <RelOp NodeId="0" PhysicalOp="Nested Loops" LogicalOp="Inner Join" EstimateRows="40" EstimateIO="0" EstimateCPU="0.2" AvgRowSize="30" EstimatedTotalSubtreeCost="1.5" Parallel="0" EstimateRebinds="0">
         <NestedLoops>
          <RelOp NodeId="1" PhysicalOp="Table Scan" LogicalOp="Table Scan" EstimateRows="1000" EstimateIO="1.0" EstimateCPU="0.1" AvgRowSize="20" EstimatedTotalSubtreeCost="1.1" Parallel="0">
           <TableScan Ordered="0"><Object Database="[db]" Schema="[dbo]" Table="[a]" Alias="[a]" IndexKind="Heap"/></TableScan>
          </RelOp>
          <RelOp NodeId="2" PhysicalOp="Index Seek" LogicalOp="Index Seek" EstimateRows="1" EstimateIO="0.003" EstimateCPU="0.0001" AvgRowSize="15" EstimatedTotalSubtreeCost="0.2" Parallel="0" EstimateRebinds="39">
           <Warnings NoJoinPredicate="true"/>
           <IndexScan Ordered="1">
            <Object Database="[db]" Schema="[dbo]" Table="[b]" Index="[ix_b_a]" IndexKind="NonClustered"/>
            <SeekPredicates><SeekPredicateNew><SeekKeys><Prefix ScanType="EQ">
             <RangeColumns><ColumnReference Column="a_id"/></RangeColumns>
             <RangeExpressions><ScalarOperator ScalarString="[db].[dbo].[a].[id]"><Identifier/></ScalarOperator></RangeExpressions>
            </Prefix></SeekKeys></SeekPredicateNew></SeekPredicates>
            <Predicate><ScalarOperator ScalarString="[db].[dbo].[b].[x]=CONVERT_IMPLICIT(int,[@1],0)"><Compare/></ScalarOperator></Predicate>
           </IndexScan>
          </RelOp>
         </NestedLoops>
        </RelOp>
       </QueryPlan>
      </StmtSimple>
     </Statements></Batch></BatchSequence>
    </ShowPlanXML>
    """

    @Test func treeCostsAndRows() throws {
        let plan = try PlanParser.showplanXML([Self.join])
        #expect(plan.nodeCount == 3)
        let root = plan.root
        #expect(root.title == "Nested Loops (Inner Join)")
        #expect(root.totalCost == 1.5)
        #expect(root.ownCost == 0.2)
        #expect(root.estimatedRows == 40)
        #expect(root.children.map(\.title) == ["Table Scan", "Index Seek"])
        let scan = root.children[0], seek = root.children[1]
        #expect(scan.relation == "[dbo].[a] [a]" || scan.relation == "[dbo].[a]")
        #expect(scan.ownCost == 1.1)
        #expect(seek.index == "[ix_b_a]")
        #expect(seek.relation == "[dbo].[b]")
        // The scan is the costliest single operator.
        #expect(plan.hotspots.first?.title == "Table Scan")
        #expect(plan.raw.contains("RelOp"))
        #expect(!plan.analyzed)
    }

    @Test func warningsAndDetails() throws {
        let plan = try PlanParser.showplanXML([Self.join])
        let scan = plan.root.children[0], seek = plan.root.children[1]
        #expect(scan.warning == "Reads the whole table")
        #expect(seek.warning == "No join predicate")
        let predicate = seek.details.first { $0.label == "Predicate" }
        #expect(predicate?.value.contains("CONVERT_IMPLICIT") == true)
        #expect(seek.details.contains { $0.label == "Seek predicate" })
        #expect(seek.details.contains { $0.label == "Estimated rebinds" && $0.value == "39" })
        // Statement-level findings land on the root.
        let warning = plan.root.warning ?? ""
        #expect(warning.contains("Seek Plan affects the plan"))
        #expect(warning.contains("Missing index suggested"))
        #expect(plan.root.details.contains { $0.label == "Missing index" && $0.value.contains("impact 87.5%") })
        #expect(plan.root.details.first?.label == "Statement")
    }

    @Test func spillAndStatistics() throws {
        let xml = """
        <ShowPlanXML xmlns="http://schemas.microsoft.com/sqlserver/2004/07/showplan"><BatchSequence><Batch><Statements>
        <StmtSimple StatementText="select 1"><QueryPlan>
         <RelOp NodeId="0" PhysicalOp="Sort" LogicalOp="Sort" EstimateRows="5" EstimateIO="0.01" EstimateCPU="0.02" EstimatedTotalSubtreeCost="0.5">
          <Warnings><SpillToTempDb SpillLevel="1"/><ColumnsWithNoStatistics><ColumnReference Column="c1"/><ColumnReference Column="c2"/></ColumnsWithNoStatistics></Warnings>
          <Sort><RelOp NodeId="1" PhysicalOp="Clustered Index Scan" LogicalOp="Clustered Index Scan" EstimateRows="5" EstimateIO="0.1" EstimateCPU="0.1" EstimatedTotalSubtreeCost="0.4">
           <IndexScan><Object Schema="[dbo]" Table="[t]" Index="[pk]"/>
            <RunTimeInformation><RunTimeCountersPerThread Thread="0" ActualRows="3"/><RunTimeCountersPerThread Thread="1" ActualRows="4"/></RunTimeInformation>
           </IndexScan></RelOp></Sort>
         </RelOp></QueryPlan></StmtSimple></Statements></Batch></BatchSequence></ShowPlanXML>
        """
        let plan = try PlanParser.showplanXML([xml])
        #expect(plan.root.title == "Sort")
        #expect(plan.root.warning?.contains("Spills to tempdb") == true)
        #expect(plan.root.warning?.contains("No statistics on: c1 c2") == true)
        #expect(plan.root.children[0].actualRows == 7)
    }

    @Test func severalStatementsShareABatchRoot() throws {
        let one = """
        <ShowPlanXML><BatchSequence><Batch><Statements>
         <StmtSimple StatementText="select 1"><QueryPlan><RelOp NodeId="0" PhysicalOp="Constant Scan" LogicalOp="Constant Scan" EstimateRows="1" EstimatedTotalSubtreeCost="0.0000001"/></QueryPlan></StmtSimple>
         <StmtSimple StatementText="select 2"><QueryPlan><RelOp NodeId="0" PhysicalOp="Constant Scan" LogicalOp="Constant Scan" EstimateRows="1" EstimatedTotalSubtreeCost="0.0000001"/></QueryPlan></StmtSimple>
        </Statements></Batch></BatchSequence></ShowPlanXML>
        """
        let plan = try PlanParser.showplanXML([one])
        #expect(plan.root.title == "Batch")
        #expect(plan.root.children.count == 2)
        let two = try PlanParser.showplanXML([one, Self.join])
        #expect(two.root.children.count == 3)
    }

    @Test func parseThroughResultRows() throws {
        let result = QueryResult(
            columns: [ColumnInfo(name: "Plan", dataType: "xml", nullable: false, isPrimaryKey: false)],
            rows: [[.text("\u{FEFF}" + Self.join)]], rowCount: 1)
        let plan = try PlanParser.parse(result, format: .mssqlShowplanXML, analyzed: false)
        #expect(plan.nodeCount == 3)
    }

    @Test func nonPlansAreErrors() {
        #expect(throws: ExplainError.self) { try PlanParser.showplanXML([]) }
        #expect(throws: ExplainError.self) { try PlanParser.showplanXML(["<not-xml"]) }
        let setOnly = "<ShowPlanXML><BatchSequence><Batch><Statements><StmtSimple StatementText=\"SET x\" StatementType=\"SET\"/></Statements></Batch></BatchSequence></ShowPlanXML>"
        #expect(throws: ExplainError.self) { try PlanParser.showplanXML([setOnly]) }
    }
}
