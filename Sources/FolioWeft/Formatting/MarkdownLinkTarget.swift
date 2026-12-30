import FolioWeftCore
import Foundation

/// A picked destination can be rendered in either notation without decoding
/// an address the writer typed. Existing links always keep their notation.
enum MarkdownLinkTarget: Hashable {
    case file(VaultPath)
    case page(VaultPath, Int)
    case heading(String)

    var title: String {
        switch self {
        case .file(let path): path.value
        case .page(let path, let number): "Page \(number) · \(path.name)"
        case .heading(let name): "# " + name
        }
    }

    var symbol: String {
        switch self {
        case .file(let path): path.name.lowercased().hasSuffix(".pdf") ? "doc.richtext" : "doc.text"
        case .page: "doc.viewfinder"
        case .heading: "textformat.size"
        }
    }

    var identifier: String {
        switch self {
        case .file(let path): "link-target-" + path.value
        case .page: "link-current-page"
        case .heading(let name): "link-heading-" + name
        }
    }

    var label: String {
        switch self {
        case .file(let path): (path.name as NSString).deletingPathExtension
        case .page(let path, let number): "\((path.name as NSString).deletingPathExtension), p. \(number)"
        case .heading(let name): name
        }
    }

    func address(_ style: MarkdownLinkDraft.Style, from source: VaultPath) -> String? {
        switch self {
        case .heading(let name):
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
            guard style == .markdown else {
                guard !name.contains("://"), !name.contains("\\") else { return nil }
                return "#" + name
            }
            return name.addingPercentEncoding(withAllowedCharacters: allowed).map { "#" + $0 }
        case .page(let path, let number):
            guard number > 0 else { return nil }
            return Self.file(path).address(style, from: source).map { $0 + "#page=\(number)" }
        case .file(let path):
            guard style == .wiki else { return path.relativeLink(from: source) }
            // A bare basename can resolve to two files. For a root-level
            // target keep the explicit relative prefix, even within the root.
            let name: String
            if !path.value.contains("/") || path.value.first?.isWhitespace == true {
                // Wiki destinations are trimmed by the reader. A relative
                // prefix keeps a leading space in a folder part of its name.
                guard let decoded = path.relativeLink(from: source).removingPercentEncoding else { return nil }
                name = decoded.hasPrefix("../") ? decoded : "./" + decoded
            } else {
                name = path.value
            }
            guard !name.contains(where: { "#|[]\\`".contains($0) || $0.isNewline }) else { return nil }
            return name
        }
    }
}
