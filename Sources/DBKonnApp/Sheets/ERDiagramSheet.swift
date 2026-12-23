import AppKit
import DBKonnCore
import DBKonnUIModel
import SwiftUI
import UniformTypeIdentifiers

/// The schema as boxes and lines. Drag boxes to tidy up, click one to follow
/// its relationships, double-click to open the table.
struct ERDiagramSheet: View {
    let session: ConnectionSession
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    @ViewState private var snapshot: SchemaSnapshot?
    @ViewState private var layout: ERLayout?
    @ViewState private var keysOnly = false
    @ViewState private var zoom = 1.0
    @ViewState private var selected: String?
    @ViewState private var search = ""
    @ViewState private var progress = "Reading schema…"
    @ViewState private var error: String?
    /// Where a box has been dragged to, kept apart from the computed layout.
    @ViewState private var moved: [String: CGSize] = [:]
    @ViewState private var dragging: (id: String, by: CGSize)?

    var body: some View {
        VStack(spacing: 0) {
            toolbar.padding(10)
            Divider()
            Group {
                if let error {
                    Text(error).foregroundStyle(theme.danger).textSelection(.enabled).padding()
                } else if let layout {
                    if layout.nodes.isEmpty {
                        Text("No tables in this schema.").foregroundStyle(theme.textMuted)
                    } else {
                        ScrollView([.horizontal, .vertical]) {
                            canvas(layout)
                                .scaleEffect(zoom, anchor: .topLeading)
                                .frame(width: canvasSize(layout).width * zoom, height: canvasSize(layout).height * zoom,
                                       alignment: .topLeading)
                        }
                    }
                } else {
                    VStack(spacing: 8) { ProgressView(); Text(progress).foregroundStyle(theme.textMuted) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.bgBase)
        }
        .frame(width: 1100, height: 720)
        .task { await load() }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Text("ER Diagram").font(.headline)
            if let layout {
                Text("\(layout.nodes.count) tables · \(layout.edges.count) relationships")
                    .font(.caption).foregroundStyle(theme.textMuted)
            }
            Spacer()
            TextField("Find table", text: $search).textFieldStyle(.roundedBorder).frame(width: 160)
            Toggle("Keys only", isOn: Binding(get: { keysOnly }, set: { keysOnly = $0; relayout() }))
            Button { zoom = max(zoom - 0.15, 0.25) } label: { Image(systemName: "minus.magnifyingglass") }
                .keyboardShortcut("-").help("Zoom out (⌘−)")
            Text("\(Int(zoom * 100))%").monospacedDigit().frame(width: 42)
            Button { zoom = min(zoom + 0.15, 2) } label: { Image(systemName: "plus.magnifyingglass") }
                .keyboardShortcut("+").help("Zoom in (⌘+)")
            Button("Reset") { moved = [:]; zoom = 1; selected = nil }
            Button("Export PNG…", action: export).disabled(layout?.nodes.isEmpty != false)
            Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }

    // MARK: - Drawing

    private func origin(_ node: ERLayout.Node) -> CGPoint {
        var p = CGPoint(x: node.x, y: node.y)
        if let m = moved[node.id] { p.x += m.width; p.y += m.height }
        if let dragging, dragging.id == node.id { p.x += dragging.by.width; p.y += dragging.by.height }
        p.x = max(p.x, 0)
        p.y = max(p.y, 0)
        return p
    }

    private func canvasSize(_ layout: ERLayout) -> CGSize {
        layout.nodes.reduce(CGSize(width: layout.width, height: layout.height)) { size, node in
            let p = origin(node)
            return CGSize(width: max(size.width, p.x + node.width + 28), height: max(size.height, p.y + node.height + 28))
        }
    }

    /// The selected table and everything one relationship away.
    private func related(_ layout: ERLayout) -> Set<String>? {
        guard let selected else { return nil }
        var set: Set<String> = [selected]
        for edge in layout.edges where edge.from == selected || edge.to == selected {
            set.formUnion([edge.from, edge.to])
        }
        return set
    }

    private func canvas(_ layout: ERLayout) -> some View {
        let size = canvasSize(layout)
        let near = related(layout)
        return ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                let nodes = Dictionary(layout.nodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                for edge in layout.edges {
                    guard let from = nodes[edge.from], let to = nodes[edge.to] else { continue }
                    let a = origin(from), b = origin(to)
                    let ay = a.y + ERLayout.anchorOffset(of: edge.fromColumn, in: from)
                    let by = b.y + ERLayout.anchorOffset(of: edge.toColumn, in: to)
                    // Leave from the side facing the other box.
                    let leftward = b.x + to.width / 2 < a.x + from.width / 2
                    let start = CGPoint(x: leftward ? a.x : a.x + from.width, y: ay)
                    let sameColumn = abs(a.x - b.x) < 1
                    let end = CGPoint(x: sameColumn ? b.x + (leftward ? 0 : to.width) : (leftward ? b.x + to.width : b.x), y: by)
                    let reach: CGFloat = sameColumn ? 50 : max(abs(end.x - start.x) / 2, 40)
                    let out: CGFloat = leftward ? -1 : 1
                    var path = Path()
                    path.move(to: start)
                    path.addCurve(
                        to: end,
                        control1: CGPoint(x: start.x + reach * out, y: start.y),
                        control2: CGPoint(x: end.x + reach * (sameColumn ? out : -out), y: end.y))
                    let lit = selected == edge.from || selected == edge.to
                    let color = lit ? theme.accent : theme.textMuted.opacity(selected == nil ? 0.55 : 0.15)
                    context.stroke(path, with: .color(color), lineWidth: lit ? 2 : 1)
                    // The dot marks the referenced end.
                    context.fill(Path(ellipseIn: CGRect(x: end.x - 3, y: end.y - 3, width: 6, height: 6)), with: .color(color))
                }
            }
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
            .onTapGesture { selected = nil }

            ForEach(layout.nodes) { node in
                let p = origin(node)
                box(node)
                    .opacity(near.map { $0.contains(node.id) ? 1 : 0.3 } ?? 1)
                    .offset(x: p.x, y: p.y)
                    .onTapGesture(count: 2) { open(node.id) }
                    .simultaneousGesture(TapGesture().onEnded { selected = node.id })
                    .gesture(
                        DragGesture(coordinateSpace: .global)
                            .onChanged { dragging = (node.id, scaled($0.translation)) }
                            .onEnded { value in
                                let by = scaled(value.translation)
                                let old = moved[node.id] ?? .zero
                                moved[node.id] = CGSize(width: old.width + by.width, height: old.height + by.height)
                                dragging = nil
                            })
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    private func scaled(_ translation: CGSize) -> CGSize {
        CGSize(width: translation.width / zoom, height: translation.height / zoom)
    }

    private func box(_ node: ERLayout.Node) -> some View {
        let found = !search.isEmpty && node.id.localizedCaseInsensitiveContains(search)
        return VStack(alignment: .leading, spacing: 0) {
            Text(node.id)
                .font(.system(size: 12, weight: .semibold)).lineLimit(1)
                .padding(.horizontal, 8)
                .frame(width: node.width, height: ERLayout.headerHeight, alignment: .leading)
                .background(theme.accent.opacity(0.18))
            ForEach(node.rows) { row in
                HStack(spacing: 5) {
                    Image(systemName: row.isPrimaryKey ? "key.fill" : row.isForeignKey ? "link" : "circle.fill")
                        .font(.system(size: row.isPrimaryKey || row.isForeignKey ? 8 : 3))
                        .foregroundStyle(row.isPrimaryKey || row.isForeignKey ? theme.accent : theme.textMuted)
                        .frame(width: 10)
                    Text(row.name).lineLimit(1)
                    Spacer(minLength: 6)
                    Text(row.type).foregroundStyle(theme.textMuted).lineLimit(1)
                }
                .font(.system(size: 10.5, design: .monospaced))
                .padding(.horizontal, 7)
                .frame(width: node.width, height: ERLayout.rowHeight)
            }
            if node.hidden > 0 {
                Text("+ \(node.hidden) more").font(.system(size: 10)).foregroundStyle(theme.textMuted)
                    .padding(.horizontal, 22).frame(height: ERLayout.rowHeight)
            }
        }
        .frame(width: node.width, height: node.height, alignment: .top)
        .foregroundStyle(theme.textPrimary)
        .background(theme.bgSurface)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(
            found || selected == node.id ? theme.accent : theme.border, lineWidth: found || selected == node.id ? 2 : 1))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    // MARK: - Actions

    private func load() async {
        do {
            let schema = session.engine.supportsSchemas
                ? session.selectedSchema ?? (session.engine == .mssql ? "dbo" : "public")
                : session.schemaArgument
            snapshot = try await SchemaSnapshot.load(from: session.connection, engine: session.engine, schema: schema) {
                progress = "Reading table \($0 + 1) of \($1)"
            }
            relayout()
        } catch is CancellationError {
        } catch {
            self.error = error.userMessage
        }
    }

    private func relayout() {
        guard let snapshot else { return }
        layout = ERLayout(snapshot, keysOnly: keysOnly)
        moved = [:]
    }

    private func open(_ name: String) {
        guard let table = session.tables.first(where: { $0.name == name && $0.kind == .table }) else { return }
        session.openTable(table)
        dismiss()
    }

    private func export() {
        guard let layout else { return }
        let renderer = ImageRenderer(
            content: canvas(layout).background(theme.bgBase)
                .environment(\.theme, theme).environment(\.colorScheme, colorScheme))
        // Retina, unless the picture would be too large for one bitmap.
        let size = canvasSize(layout)
        renderer.scale = min(2, 16000 / max(size.width, size.height))
        guard let image = renderer.cgImage,
              let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { error = "The diagram is too large to export."; return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "er-diagram.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try data.write(to: url) } catch { self.error = error.localizedDescription }
    }
}
