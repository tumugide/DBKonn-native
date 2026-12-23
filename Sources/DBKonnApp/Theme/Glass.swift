import AppKit
import SwiftUI

// The macOS theme's materials. Glass is for what floats over the content:
// side panels, the active tab, Run, cards. Rows and SQL stay on an opaque
// background, where they are easiest to read.
//
// Every modifier here only swaps what is drawn behind a view, so changing the
// theme never rebuilds the view and loses its state (the editor's undo, say).

extension Theme {
    /// Behind chrome that sits straight on the window: nothing under glass,
    /// so the window's own material shows.
    var chrome: Color { usesGlass ? .clear : bgSurface }
    /// Between panels a glass theme leaves a gap where the others draw a line.
    var divider: Color { usesGlass ? .clear : border }
}

/// Liquid Glass on macOS 26 and later, a system material before that. Both
/// turn solid by themselves under Reduce Transparency.
struct Glass<S: InsettableShape>: View {
    let shape: S
    var tint: Color?

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            Color.clear.glassEffect(.regular.tint(tint), in: shape)
        } else {
            fallback
        }
        #else
        fallback
        #endif
    }

    private var fallback: some View {
        shape.fill(.regularMaterial)
            .overlay { if let tint { shape.fill(tint) } }
            .overlay { shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1) }
    }
}

/// An AppKit material that shows what is behind the window.
struct WindowMaterial: NSViewRepresentable {
    let material: NSVisualEffectView.Material

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        view.material = material
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) { view.material = material }
}

extension View {
    /// The main window's background, up under the title bar.
    func windowBackdrop(_ theme: Theme) -> some View {
        background {
            if theme.usesGlass {
                WindowMaterial(material: .underWindowBackground).ignoresSafeArea()
            } else {
                theme.bgBase.ignoresSafeArea()
            }
        }
    }

    /// A side panel: floating glass, or a flat column.
    func sidePanel(_ theme: Theme) -> some View {
        clipShape(RoundedRectangle(cornerRadius: theme.usesGlass ? 14 : 0, style: .continuous))
            .background {
                if theme.usesGlass {
                    Glass(shape: RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else {
                    theme.bgSurface
                }
            }
            .padding(.leading, theme.usesGlass ? 8 : 0)
    }

    /// The open tab's content: an opaque rounded card, or edge to edge.
    func contentCard(_ theme: Theme) -> some View {
        let shape = RoundedRectangle(cornerRadius: theme.usesGlass ? 12 : 0, style: .continuous)
        return background(theme.bgBase)
            .clipShape(shape)
            .overlay { shape.strokeBorder(theme.usesGlass ? theme.border : .clear, lineWidth: 1).allowsHitTesting(false) }
            .padding(.horizontal, theme.usesGlass ? 8 : 0)
    }

    /// A small card over content, such as the loading spinner.
    func floatingCard(_ theme: Theme, cornerRadius: CGFloat = 8) -> some View {
        let radius = theme.usesGlass ? cornerRadius + 4 : cornerRadius
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background {
            if theme.usesGlass {
                Glass(shape: shape)
            } else {
                shape.fill(theme.bgOverlay.opacity(0.95))
                shape.strokeBorder(theme.border, lineWidth: 1)
            }
        }
    }
}
