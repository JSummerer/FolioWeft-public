import AppKit

/// PDFs from Finder can be dropped anywhere on the window. A note's text view
/// takes drags first and would insert the file's path, so it asks here as well.
struct PDFDrop {
    /// True while PDFs are over the window. Returns whether they can be added now.
    let hover: (Bool) -> Bool
    let add: ([URL]) -> Void

    /// Nil unless everything in the drag is a PDF file.
    static func files(on pasteboard: NSPasteboard) -> [URL]? {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                          options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard urls.count == pasteboard.pasteboardItems?.count, arePDFs(urls) else { return nil }
        return urls
    }

    static func arePDFs(_ urls: [URL]) -> Bool {
        !urls.isEmpty && urls.allSatisfy { $0.isFileURL && $0.pathExtension.lowercased() == "pdf" }
    }
}
