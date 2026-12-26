import SwiftUI
import AppKit

private struct MacGlassKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var quantGlass: Bool {
        get { self[MacGlassKey.self] }
        set { self[MacGlassKey.self] = newValue }
    }
}

/// Keep content identity stable across theme changes. A panel may own a
/// running operation and a field may be the window's first responder.
private struct NavigationSurface: ViewModifier {
    @Environment(\.quantGlass) private var enabled
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let radius: CGFloat
    let interactive: Bool

    @ViewBuilder func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            let responds = interactive && isEnabled && !reduceMotion
            content.glassEffect(enabled ? .regular.interactive(responds) : .identity, in: shape)
        } else {
            content.background { if enabled { shape.fill(.regularMaterial) } }
        }
        #else
        content.background { if enabled { shape.fill(.regularMaterial) } }
        #endif
    }
}

extension View {
    func navigationGlass(_ radius: CGFloat, interactive: Bool = false) -> some View {
        modifier(NavigationSurface(radius: radius, interactive: interactive))
    }
}

/// Keep headers outside the scroll view. A safe-area inset still allows
/// rows to scroll behind the hidden title bar, above the visible controls.
struct MacBarBackground: View {
    @Environment(\.quantGlass) private var glass
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        // The window supplies the material. Only the controls carry glass.
        (glass ? Color.clear : MacCanvas.classic(scheme))
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())
            .overlay(alignment: .bottom) {
                if glass {
                    Rectangle().fill(.primary.opacity(contrast == .increased ? 0.38 : 0.08)).frame(height: 0.5)
                } else { Divider() }
            }
    }
}

enum MacCanvas {
    static func classic(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.046, green: 0.046, blue: 0.056) : Color(white: 0.99)
    }
}

/// Native window material samples the desktop. Tint the reading area with a
/// semantic system colour, leaving the sidebar and controls on a separate layer.
struct MacWindowSurface: ViewModifier {
    let glass: Bool
    func body(content: Content) -> some View {
        content
            .containerBackground(glass ? AnyShapeStyle(.regularMaterial) : AnyShapeStyle(Color(nsColor: .windowBackgroundColor)), for: .window)
            .toolbarBackgroundVisibility(glass ? .hidden : .automatic, for: .windowToolbar)
    }
}

struct MacBarButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.quantGlass) private var glass
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovered = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color.primary)
            .background {
                Capsule().fill(.primary.opacity(configuration.isPressed ? 0.18 : hovered ? 0.10 : glass ? 0.045 : 0))
                    .navigationGlass(18, interactive: true)
            }
            .overlay { Capsule().strokeBorder(.primary.opacity(contrast == .increased ? 0.5 : 0)).allowsHitTesting(false) }
            .opacity(enabled ? 1 : 0.45)
            .onHover { hovered = $0 }
    }
}

struct MacSearchField: View {
    let prompt: String
    @Binding var query: String
    var focus: FocusState<Bool>.Binding? = nil
    var shortcut = false
    var submit: () -> Void = {}
    @FocusState private var localFocus: Bool
    @Environment(\.quantGlass) private var glass
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let field = focus ?? $localFocus
        let shape = RoundedRectangle(cornerRadius: glass ? 18 : 9, style: .continuous)
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").font(.body.weight(.medium)).accessibilityHidden(true)
            TextField(prompt, text: $query).textFieldStyle(.plain)
                .focused(field).onSubmit(submit)
                .onExitCommand { query = ""; field.wrappedValue = false }
                .accessibilityLabel(prompt)
            if query.isEmpty {
                if shortcut && !field.wrappedValue {
                    Text("⌘K").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            } else {
                Button {
                    query = ""
                    field.wrappedValue = true
                } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 17, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .accessibilityLabel("Clear search").help("Clear search")
            }
        }
        .padding(.horizontal, 11).frame(height: glass ? 34 : 32)
        .contentShape(shape)
        .background {
            shape.fill(.primary.opacity(0.045)).navigationGlass(17)
                .onTapGesture { field.wrappedValue = true }
        }
        .overlay {
            shape.strokeBorder(field.wrappedValue ? Color(nsColor: .keyboardFocusIndicatorColor) :
                .primary.opacity(contrast == .increased ? 0.55 : glass ? 0.08 : 0.13),
                lineWidth: field.wrappedValue ? 2 : 1).allowsHitTesting(false)
        }
    }
}

struct MacPageBar<Actions: View>: View {
    let title: String
    @ViewBuilder var actions: () -> Actions
    var body: some View {
        HStack(spacing: 10) {
            Text(title).font(.system(size: 22, weight: .bold)).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            HStack(spacing: 8) { actions() }
        }
        .padding(.horizontal, 22).frame(height: 64)
        .background { MacBarBackground() }
    }
}
