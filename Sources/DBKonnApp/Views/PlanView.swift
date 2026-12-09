import AppKit
import DBKonnCore
import DBKonnUIModel
import SwiftUI

/// Runs Explain from the toolbar and the menu.
@MainActor
enum ExplainAction {
    static func run(_ tab: QueryTab, analyze: Bool) {
        tab.explain(analyze: analyze) { detail in confirmAnalyze(detail) }
    }

    /// Analyze executes the statement: ask first. (A connection marked as
    /// production asks through its own guard instead.)
    private static func confirmAnalyze(_ detail: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Analyze executes this statement"
        alert.informativeText = detail
        alert.addButton(withTitle: "Run Analyze")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// The execution plan of the last Explain: a tree with the costliest
/// operations marked, and the raw text or JSON beside it.
struct PlanSheet: View {
    let tab: QueryTab
    @Environment(\.theme) private var theme
    @ViewState private var showRaw = false
    @ViewState private var selectedID: Int?

    var body: some View {
        VStack(spacing: 0) {
            if let outcome = tab.explainOutcome {
                header(outcome)
                Rectangle().fill(theme.border).frame(height: 1)
                if let note = outcome.note ?? (outcome.analyze && outcome.plan != nil ? analyzeNote : nil) {
                    banner(note)
                }
                if let error = outcome.error {
                    ScrollView {
                        Text(error)
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(theme.danger)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                    }
                } else if let plan = outcome.plan {
                    if showRaw { raw(plan) } else { tree(plan) }
                }
                Rectangle().fill(theme.border).frame(height: 1)
                footer(outcome)
            }
        }
        .frame(minWidth: 780, idealWidth: 920, minHeight: 440, idealHeight: 580)
        .background(theme.bgBase)
        .foregroundStyle(theme.textPrimary)
        .font(theme.uiFont(12))
    }

    private var analyzeNote: String { "Analyze executed the statement, so rows and times are measured." }

    // MARK: - Parts

    private func header(_ outcome: ExplainOutcome) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("Query Plan").font(theme.uiFont(14, weight: .semibold))
                Text(outcome.engine.uiName).foregroundStyle(theme.textMuted)
                if outcome.analyze {
                    Text("ANALYZE")
                        .font(theme.uiFont(10, weight: .semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(theme.accent.opacity(0.18), in: RoundedRectangle(cornerRadius: 3))
                        .foregroundStyle(theme.accent)
                }
                Spacer()
                if outcome.plan != nil {
                    HStack(spacing: 1) {
                        modeButton("Tree", active: !showRaw) { showRaw = false }
                        modeButton("Raw", active: showRaw) { showRaw = true }
                    }
                    .background(theme.bgOverlay, in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(theme.border, lineWidth: 1))
                }
            }
            if !outcome.sql.isEmpty {
                Text(outcome.sql.replacingOccurrences(of: "\n", with: " "))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
            if let plan = outcome.plan {
                HStack(spacing: 16) {
                    if let ms = plan.planningTimeMs { stat("Planning", "\(format(ms)) ms") }
                    if let ms = plan.executionTimeMs { stat("Execution", "\(format(ms)) ms") }
                    if let cost = plan.root.totalCost ?? plan.root.children.first?.totalCost { stat("Cost", format(cost)) }
                    stat("Operations", "\(plan.nodeCount)")
                    if let hot = plan.hotspots.first {
                        stat("Hottest", [hot.title, hot.relation].compactMap { $0 }.joined(separator: " "))
                    }
                }
            }
        }
        .padding(14)
        .background(theme.bgSurface)
    }

    private func banner(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle")
            Text(text)
            Spacer()
        }
        .font(theme.uiFont(11))
        .foregroundStyle(theme.textSecondary)
        .padding(.horizontal, 14).padding(.vertical, 6)
        .background(theme.bgSurface.opacity(0.6))
    }

    private func modeButton(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .padding(.horizontal, 12).padding(.vertical, 3)
                .background(active ? theme.selection : .clear, in: RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(theme.uiFont(10)).foregroundStyle(theme.textMuted)
            Text(value).font(theme.uiFont(12, weight: .medium)).lineLimit(1)
        }
    }

    private func tree(_ plan: QueryPlan) -> some View {
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(plan.rows) { row in
                    nodeRow(row, analyzed: plan.analyzed)
                    if selectedID == row.id, !row.node.details.isEmpty {
                        details(row)
                    }
                }
            }
            .frame(minWidth: 740, alignment: .leading)
            .padding(.vertical, 6)
        }
    }

    private func nodeRow(_ row: PlanRow, analyzed: Bool) -> some View {
        let node = row.node
        let selected = selectedID == row.id
        return HStack(spacing: 8) {
            Rectangle().fill(node.isHot ? theme.danger : .clear).frame(width: 3)
            Spacer().frame(width: CGFloat(row.depth) * 18)
            Text(node.title).font(theme.uiFont(12, weight: .semibold)).lineLimit(1)
            if let relation = node.relation {
                Text(relation).foregroundStyle(theme.accent).lineLimit(1)
            }
            if let index = node.index {
                Text("using \(index)").foregroundStyle(theme.textMuted).lineLimit(1)
            }
            if let warning = node.warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .labelStyle(.titleAndIcon)
                    .font(theme.uiFont(10.5))
                    .foregroundStyle(theme.danger)
                    .lineLimit(1)
            }
            Spacer(minLength: 16)
            metrics(node, analyzed: analyzed)
            heatBar(node)
        }
        .padding(.trailing, 14)
        .frame(height: 26)
        .background(rowBackground(node, selected: selected))
        .contentShape(Rectangle())
        .onTapGesture { selectedID = selected ? nil : row.id }
        .help(node.isHot ? "One of the most expensive operations in this plan" : "")
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText(node))
    }

    private func rowBackground(_ node: PlanNode, selected: Bool) -> some ShapeStyle {
        if selected { return AnyShapeStyle(theme.selection) }
        if node.isHot { return AnyShapeStyle(theme.danger.opacity(0.06 + 0.16 * node.heat)) }
        return AnyShapeStyle(Color.clear)
    }

    private func metrics(_ node: PlanNode, analyzed: Bool) -> some View {
        HStack(spacing: 12) {
            if let cost = node.totalCost { metric("cost", format(cost)) }
            if let actual = node.actualRows {
                metric("rows", format(actual) + (node.estimatedRows.map { " / est. \(format($0))" } ?? ""))
            } else if let estimate = node.estimatedRows {
                metric("rows", "~" + format(estimate))
            }
            if let loops = node.loops, loops > 1 { metric("loops", format(loops)) }
            if let own = node.selfTimeMs { metric("self", "\(format(own)) ms") }
        }
        .font(theme.uiFont(11))
        .foregroundStyle(theme.textSecondary)
    }

    private func metric(_ label: String, _ value: String) -> some View {
        HStack(spacing: 3) {
            Text(label).foregroundStyle(theme.textMuted)
            Text(value)
        }
    }

    private func heatBar(_ node: PlanNode) -> some View {
        ZStack(alignment: .leading) {
            Capsule().fill(theme.border.opacity(0.5))
            Capsule().fill(node.isHot ? theme.danger : theme.accent.opacity(0.6))
                .frame(width: max(0, 56 * node.heat))
        }
        .frame(width: 56, height: 4)
        .opacity(node.heat > 0 ? 1 : 0)
    }

    private func details(_ row: PlanRow) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(row.node.details.enumerated()), id: \.offset) { _, detail in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(detail.label).foregroundStyle(theme.textMuted).frame(width: 150, alignment: .trailing)
                    Text(detail.value).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                }
            }
        }
        .font(theme.uiFont(11))
        .padding(.leading, 11 + CGFloat(row.depth) * 18 + 20)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.bgSurface.opacity(0.5))
    }

    private func raw(_ plan: QueryPlan) -> some View {
        ScrollView([.vertical, .horizontal]) {
            Text(plan.raw)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
        }
    }

    private func footer(_ outcome: ExplainOutcome) -> some View {
        HStack(spacing: 10) {
            if let plan = outcome.plan {
                Button("Copy Raw") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(plan.raw, forType: .string)
                }
            }
            if ExplainRequest.supportsAnalyze(outcome.engine), !outcome.analyze, outcome.error == nil {
                Button("Run with Analyze…") {
                    tab.showingPlan = false
                    ExplainAction.run(tab, analyze: true)
                }
                .help("Executes the statement to measure real rows and times")
            }
            Spacer()
            Text("\(outcome.elapsedMs) ms").foregroundStyle(theme.textMuted)
            Button("Close") { tab.showingPlan = false }
                .keyboardShortcut(.cancelAction)
        }
        .buttonStyle(.borderless)
        .tint(theme.accent)
        .font(theme.uiFont(11))
        .padding(.horizontal, 14).frame(height: 34)
        .background(theme.bgSurface)
    }

    // MARK: - Formatting

    private func format(_ value: Double) -> String {
        if value >= 1000 { return value.formatted(.number.precision(.fractionLength(0))) }
        if value == value.rounded() { return String(Int(value)) }
        return value.formatted(.number.precision(.fractionLength(0...2)))
    }

    private func accessibilityText(_ node: PlanNode) -> String {
        var parts = [node.title]
        if let relation = node.relation { parts.append("on \(relation)") }
        if node.isHot { parts.append("expensive") }
        if let warning = node.warning { parts.append(warning) }
        return parts.joined(separator: ", ")
    }
}
