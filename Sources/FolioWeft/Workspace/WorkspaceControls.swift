import SwiftUI

enum WorkspaceMetrics {
    struct Pane {
        let minimum: CGFloat
        let initial: CGFloat
        let maximum: CGFloat
    }

    static let files = Pane(minimum: 182, initial: 248, maximum: 440)
    static let connections = Pane(minimum: 220, initial: 264, maximum: 440)
}

extension View {
    func workspacePane(_ pane: WorkspaceMetrics.Pane) -> some View {
        frame(minWidth: pane.minimum, idealWidth: pane.initial, maxWidth: pane.maximum)
    }

    func workspaceHeader() -> some View {
        VStack(spacing: 0) {
            frame(height: 39)
            WorkspaceTheme.line.frame(height: 1)
        }
    }
}

/// The primary action on the welcome screen and in an empty workspace.
struct WorkspacePrimaryStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let surface = PixelPlate(step: 4)
        configuration.label
            .foregroundStyle(.white)
            .background {
                surface.fill(WorkspaceTheme.indigo)
                surface.fill(WorkspaceTheme.violet)
                    .padding(.bottom, configuration.isPressed ? 0 : 3)
            }
            .brightness(configuration.isPressed ? -0.10 : 0)
    }
}

/// The same shape and feedback for the rail, toolbar tools and pane actions.
/// Selection stays visible after the pointer has left a tool.
struct WorkspaceToolStyle: ButtonStyle {
    var color = WorkspaceTheme.muted
    var selected = false
    var hoverOpacity: Double = 0.13

    func makeBody(configuration: Configuration) -> some View {
        Tool(label: configuration.label, color: color, selected: selected,
             pressed: configuration.isPressed, hoverOpacity: hoverOpacity)
    }

    private struct Tool: View {
        let label: ButtonStyleConfiguration.Label
        let color: Color
        let selected: Bool
        let pressed: Bool
        let hoverOpacity: Double
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovered = false

        var body: some View {
            let shape = PixelPlate()
            let tint = selected ? WorkspaceTheme.accent : (hovered && isEnabled ? WorkspaceTheme.text : color)
            label
                .foregroundStyle(tint.opacity(isEnabled ? 1 : 0.42))
                .background(selected || pressed ? WorkspaceTheme.accent.opacity(pressed ? 0.26 : 0.14)
                            : hovered && isEnabled ? WorkspaceTheme.muted.opacity(hoverOpacity) : .clear, in: shape)
                .contentShape(shape)
                .onHover { hovered = $0 }
        }
    }
}

extension View {
    /// A shared inset surface for editable fields, with a visible focus edge on either theme.
    func workspaceField(focused: Bool, radius: CGFloat = 7) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(WorkspaceTheme.canvas, in: shape)
            .overlay {
                shape.strokeBorder(focused ? WorkspaceTheme.accent : WorkspaceTheme.line,
                                   lineWidth: focused ? 1.5 : 1)
                    .allowsHitTesting(false)
            }
    }
}

/// Use the same readable hint as Search. AppKit dims a native placeholder
/// again inside a plain field, even when it already uses a secondary color.
struct WorkspaceTextInput: View {
    let title: LocalizedStringKey
    @Binding var text: String
    let prompt: LocalizedStringKey

    var body: some View {
        TextField("", text: $text)
            .textFieldStyle(.plain)
            .accessibilityLabel(Text(title))
            .foregroundStyle(WorkspaceTheme.text)
            .background(alignment: .leading) {
                if text.isEmpty {
                    Text(prompt)
                        .foregroundStyle(WorkspaceTheme.muted)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

struct NoteEntryHeader: View {
    let title: LocalizedStringKey
    let systemImage: String

    var body: some View {
        Label {
            Text(title).foregroundStyle(WorkspaceTheme.text)
        } icon: {
            Image(systemName: systemImage)
                .foregroundStyle(WorkspaceTheme.accent)
                .frame(width: 30, height: 30)
                .background(WorkspaceTheme.accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 8))
        }
        .font(.title2.weight(.semibold))
        .accessibilityAddTraits(.isHeader)
    }
}
