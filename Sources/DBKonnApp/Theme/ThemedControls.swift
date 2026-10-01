import SwiftUI

/// A pop-up menu drawn in the current theme. SwiftUI's `.borderlessButton`
/// menu style and the default `Picker` are NSPopUpButton-backed and ignore
/// `foregroundStyle`, so they stay system white under BIOS.
struct ThemedMenu<Label: View, Content: View>: View {
    var bordered = false
    @ViewBuilder var content: () -> Content
    @ViewBuilder var label: () -> Label
    @Environment(\.theme) private var theme

    var body: some View {
        Menu(content: content) {
            HStack(spacing: 4) {
                label()
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
            }
            .foregroundStyle(theme.textPrimary)
            .padding(.horizontal, bordered ? 6 : 2)
            .padding(.vertical, bordered ? 3 : 0)
            .frame(maxWidth: bordered ? .infinity : nil, alignment: .leading)
            .background {
                if bordered {
                    RoundedRectangle(cornerRadius: 4).fill(theme.bgOverlay)
                    RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border, lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .tint(theme.accent)
        .font(theme.uiFont(11))
        .fixedSize(horizontal: !bordered, vertical: true)
    }
}

/// A themed replacement for a menu-style `Picker` over plain values.
struct ThemedPicker<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(value: Value, title: String)]

    var body: some View {
        ThemedMenu(bordered: true) {
            ForEach(options, id: \.value) { option in
                Button {
                    selection = option.value
                } label: {
                    if option.value == selection {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.title)
                    }
                }
            }
        } label: {
            Text(options.first { $0.value == selection }?.title ?? "—").lineLimit(1)
            Spacer(minLength: 0)
        }
    }
}

/// A themed spinner in a card, laid over content with `.overlay`. Being an
/// overlay it never takes part in layout, so showing it can't resize what
/// it covers.
struct LoadingOverlay: View {
    var label: String?
    var dimmed = true
    @Environment(\.theme) private var theme

    var body: some View {
        ZStack {
            if dimmed { theme.bgBase.opacity(0.45) }
            VStack(spacing: 8) {
                ProgressView().controlSize(.regular).tint(theme.accent)
                if let label { Text(label).font(theme.uiFont(11)).foregroundStyle(theme.textSecondary) }
            }
            .padding(14)
            .background(theme.bgOverlay.opacity(0.95), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.border, lineWidth: 1))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .transition(.opacity)
    }
}
