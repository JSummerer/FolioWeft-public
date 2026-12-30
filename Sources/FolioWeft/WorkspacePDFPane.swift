import FolioWeftCore
import SwiftUI

struct WorkspacePDFPane: View {
    @Bindable var session: VaultSession
    @State private var renaming = false

    var body: some View {
        VStack(spacing: 0) {
            if let source = session.reader.source {
                heading(source).workspaceHeader()
                if let find = session.reader.find {
                    PDFFindBar(reader: session.reader, find: find)
                    separator
                }
                if let page = session.quotePage {
                    QuoteVerification(session: session, page: page)
                        .id([session.connectionsVersion, session.reader.mountID])
                }
                NativePDFView(reader: session.reader)
                    .accessibilityIdentifier("pdf-reader")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(8)
                    .background(WorkspaceTheme.canvas)
                separator
                navigation
                separator
                if session.reader.needsPageConfirmation {
                    HStack(spacing: 8) {
                        Label("Selection unavailable. Select text again or save this page.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(WorkspaceTheme.gold)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button("Save Whole Page") {
                            session.capture(selection: nil, confirmingWholePage: true)
                        }
                        .controlSize(.small)
                        .disabled(session.isImportingPDF)
                        .accessibilityIdentifier("confirm-whole-page")
                    }
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(WorkspaceTheme.gold.opacity(0.10))
                    separator
                }
                PDFCaptureBar(session: session)
            }
        }
        .background(WorkspaceTheme.panel)
        .onAppear { session.reader.view.backgroundColor = WorkspaceTheme.canvasNS }
        .sheet(isPresented: $renaming) {
            if let source = session.reader.source {
                NameDialog(title: "Rename PDF", systemImage: "doc.richtext", identifier: "source", confirm: { name in
                    renaming = false
                    session.renameCurrentPDF(to: name)
                    return nil
                }, filename: source.name)
            }
        }
    }

    private var separator: some View {
        Rectangle().fill(WorkspaceTheme.line).frame(height: 1)
    }

    private func heading(_ source: VaultPath) -> some View {
        HStack(spacing: 4) {
            Label {
                Text(session.title(for: source))
                    .foregroundStyle(WorkspaceTheme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } icon: {
                PixelGlyph.pdf
                    .foregroundStyle(WorkspaceTheme.gold)
                    .accessibilityHidden(true)
            }
            .font(.system(size: 12, weight: .semibold))
            .layoutPriority(1)
            .help(source.value)
            .accessibilityIdentifier("reader-source")
            PDFSearchCoverage(session: session, source: source).id(source)
            Spacer(minLength: 4)
            Button {
                session.showingSourceUses.toggle()
            } label: {
                Label("Uses", systemImage: "text.book.closed")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 7)
                    .frame(height: 28)
                    .fixedSize()
                    .contentShape(Rectangle())
            }
            .buttonStyle(WorkspaceToolStyle(selected: session.showingSourceUses))
            .help("Where your notes use this PDF or its saved passages")
            .accessibilityIdentifier("open-source-passages")
            .popover(isPresented: $session.showingSourceUses, arrowEdge: .bottom) {
                SourceUsesView(session: session, source: source)
                    .id(source)
                    .frame(width: 526, height: 550)
                    .currentConnections(in: session)
            }
            Menu {
                Button("Rename PDF…") { renaming = true }
                    .accessibilityIdentifier("rename-pdf")
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 26, height: 28)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(WorkspaceToolStyle())
            .menuIndicator(.hidden)
            .fixedSize()
            .help("PDF Actions")
            .accessibilityLabel("PDF Actions")
            .accessibilityIdentifier("pdf-actions")
            Button(action: session.closePDF) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 26, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WorkspaceToolStyle())
            .help("Close PDF")
            .accessibilityLabel("Close PDF")
            .accessibilityIdentifier("close-pdf")
        }
        .padding(.horizontal, 12)
    }

    private var navigation: some View {
        let reader = session.reader
        return HStack(spacing: 4) {
            Button { reader.go(to: reader.page - 1) } label: {
                navigationIcon("chevron.left")
            }
            .disabled(reader.page <= 1)
            .help("Previous Page")
            .accessibilityLabel("Previous Page")
            .accessibilityIdentifier("previous-page")

            Text("Page \(reader.page) of \(reader.pageCount)")
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(WorkspaceTheme.text)
                .lineLimit(1)
                .padding(.horizontal, 4)
                .accessibilityIdentifier("page-number")

            Button { reader.go(to: reader.page + 1) } label: {
                navigationIcon("chevron.right")
            }
            .disabled(reader.page >= reader.pageCount)
            .help("Next Page")
            .accessibilityLabel("Next Page")
            .accessibilityIdentifier("next-page")

            Spacer(minLength: 4)

            Button { reader.find == nil ? reader.openFind() : reader.closeFind() } label: {
                navigationIcon("text.magnifyingglass")
            }
            .buttonStyle(WorkspaceToolStyle(selected: reader.find != nil))
            .help("Find in PDF (⌥⌘F)")
            .accessibilityLabel("Find in PDF")
            .accessibilityIdentifier("find-in-pdf")
            Button { reader.view.zoomOut(nil) } label: { navigationIcon("minus.magnifyingglass") }
                .help("Zoom Out")
                .accessibilityLabel("Zoom Out")
            Button { reader.view.zoomIn(nil) } label: { navigationIcon("plus.magnifyingglass") }
                .help("Zoom In")
                .accessibilityLabel("Zoom In")
            Button { reader.view.autoScales = true } label: { navigationIcon("arrow.up.left.and.arrow.down.right") }
                .help("Fit Page")
                .accessibilityLabel("Fit Page")
        }
        .buttonStyle(WorkspaceToolStyle())
        .padding(.horizontal, 12)
        .frame(height: 35)
    }

    private func navigationIcon(_ icon: String) -> some View {
        Image(systemName: icon)
            .font(.system(size: 12, weight: .medium))
            .frame(width: 26, height: 26)
            .contentShape(Rectangle())
    }
}

/// Separate subview so typing in the capture reason field doesn't invalidate the surrounding PDF pane.
private struct PDFCaptureBar: View {
    @Bindable var session: VaultSession
    @FocusState private var enteringReason: Bool

    var body: some View {
        let hasSelection = session.reader.hasSelection
        let disabled = session.isImportingPDF || session.reader.needsPageConfirmation
        HStack(spacing: 8) {
            WorkspaceTextInput(title: "Capture Reason", text: $session.captureReason, prompt: "Reason (optional)")
                .font(.system(size: 12))
                .padding(.horizontal, 9)
                .frame(height: 28)
                .workspaceField(focused: enteringReason)
                .focused($enteringReason)
                .onSubmit {
                    if !disabled { session.capture() }
                }
                .accessibilityIdentifier("capture-reason")
                .id(session.reasonLocation)
            Button(action: session.capture) {
                Label(hasSelection ? "Save Selection" : "Save Page", systemImage: "bookmark")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 11)
                    .frame(height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WorkspacePrimaryStyle())
            .opacity(disabled ? 0.45 : 1)
            .fixedSize()
            .help(hasSelection ? "Save selected text (⇧⌘S)" : "Save current page (⇧⌘S)")
            .disabled(disabled)
            .accessibilityLabel("Save Passage")
            .accessibilityIdentifier("save-passage")
        }
        .padding(.horizontal, 12)
        .frame(height: 46)
    }
}
