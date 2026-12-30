import SwiftUI

/// An exact alternative to dragging through thousands of steps or paging
/// through a wide folder. Item numbers are one-based, link steps start at 0.
struct GraphDepthRangeButton: View {
    let title: String
    let destination: String
    let bounds: ClosedRange<Int>
    let identifier: String
    let go: (Int) -> Void
    @State private var presented = false
    @State private var text = ""
    @State private var focused = false

    private var value: Int? {
        guard let number = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              bounds.contains(number) else { return nil }
        return number
    }

    var body: some View {
        Button {
            text = ""
            presented = true
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: title).monospacedDigit()
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .padding(.horizontal, 4).frame(height: 25)
        }
        .fixedSize()
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
        .help("Jump to \(destination) by number")
        .popover(isPresented: $presented) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Jump to \(destination)").fontWeight(.semibold)
                HStack {
                    WorkspaceSearchField(text: $text, prompt: "\(bounds.lowerBound)–\(bounds.upperBound)",
                                         identifier: "graph-3d-jump", editing: { focused = $0 }, move: { _ in },
                                         submit: { if let value { jump(value) } }, cancel: { presented = false })
                        .padding(.horizontal, 8).frame(height: 28).workspaceField(focused: focused)
                    Button("Go") { if let value { jump(value) } }
                        .buttonStyle(.borderedProminent).disabled(value == nil)
                        .accessibilityIdentifier("graph-3d-jump-go")
                }
                HStack {
                    Button("First · \(bounds.lowerBound)") { jump(bounds.lowerBound) }
                        .accessibilityIdentifier("graph-3d-jump-first")
                    Spacer()
                    Button("Last · \(bounds.upperBound)") { jump(bounds.upperBound) }
                        .accessibilityIdentifier("graph-3d-jump-last")
                }
                .buttonStyle(.link)
            }
            .font(.system(size: 12))
            .frame(width: 192).padding(14)
        }
    }

    private func jump(_ number: Int) {
        presented = false
        go(number)
    }
}
