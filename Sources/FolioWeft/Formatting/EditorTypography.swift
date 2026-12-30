import AppKit

/// Precomputed fonts, locked paragraph styles, and caches for one editor zoom size.
/// Text zoom changes the measure and fonts together; the toolbar and AppKit text
/// container share `inset` even in a resizable Quick Edit window.
struct EditorTypography {
    static let standard = 17
    static let sizes = 13...26
    static let inset: CGFloat = 28

    private struct Heading {
        let font: NSFont
        let bold: NSFont
        let italic: NSFont
        let boldItalic: NSFont
        let paragraph: NSParagraphStyle
        let syntaxOffset: CGFloat
        let lineHeight: CGFloat
        let baseline: CGFloat
    }

    let size: Int
    let bodyFont: NSFont
    let boldFont: NSFont
    let italicFont: NSFont
    let boldItalicFont: NSFont
    let semiboldFont: NSFont
    let semiboldItalicFont: NSFont
    let codeFont: NSFont
    let markupFont: NSFont
    let boxFont: NSFont
    let bodyLineHeight: CGFloat
    let bodyBaseline: CGFloat
    let codeLineHeight: CGFloat
    let codeBaseline: CGFloat
    let bodyParagraph: NSParagraphStyle
    let codeParagraph: NSParagraphStyle
    let quoteParagraph: NSParagraphStyle
    let rhythm: MarkdownLayoutManager.LineRhythm

    let bodyAttributes: [NSAttributedString.Key: Any]
    let sourceAttributes: [NSAttributedString.Key: Any]
    let codeBlockAttributes: [NSAttributedString.Key: Any]
    let inlineCodeAttributes: [NSAttributedString.Key: Any]
    let markupAttributes: [NSAttributedString.Key: Any]
    let highlightBackground: NSColor
    let tableStripeBackground: NSColor
    let tableRuleColor: NSColor
    let tablePipeAttributes: [NSAttributedString.Key: Any]
    let tableSeparatorAttributes: [NSAttributedString.Key: Any]

    private let headings: [Heading]

    init(_ requested: Int = standard) {
        size = min(max(requested, Self.sizes.lowerBound), Self.sizes.upperBound)
        let points = CGFloat(size)
        let manager = NSFontManager.shared
        let metrics = NSLayoutManager()

        bodyFont = NSFont.systemFont(ofSize: points)
        boldFont = manager.convert(bodyFont, toHaveTrait: .boldFontMask)
        italicFont = manager.convert(bodyFont, toHaveTrait: .italicFontMask)
        boldItalicFont = manager.convert(boldFont, toHaveTrait: .italicFontMask)
        semiboldFont = NSFont.systemFont(ofSize: points, weight: .semibold)
        semiboldItalicFont = manager.convert(semiboldFont, toHaveTrait: .italicFontMask)
        markupFont = NSFont.systemFont(ofSize: max(11, (points * 0.79).rounded()), weight: .medium)
        boxFont = NSFont.monospacedSystemFont(ofSize: max(10, (points * 0.60).rounded()), weight: .regular)
        codeFont = NSFont.monospacedSystemFont(ofSize: max(12, points - 3), weight: .regular)

        bodyLineHeight = metrics.defaultLineHeight(for: bodyFont)
        bodyBaseline = metrics.defaultBaselineOffset(for: bodyFont)
        codeLineHeight = metrics.defaultLineHeight(for: codeFont)
        codeBaseline = metrics.defaultBaselineOffset(for: codeFont)

        let bodySpacing = (points * 0.35).rounded()
        bodyParagraph = Self.lockedParagraph(lineHeight: bodyLineHeight, lineSpacing: bodySpacing)
        codeParagraph = Self.lockedParagraph(lineHeight: codeLineHeight, lineSpacing: bodySpacing)
        quoteParagraph = Self.lockedParagraph(
            lineHeight: bodyLineHeight,
            lineSpacing: (points * 0.30).rounded(),
            firstLineHeadIndent: (points / 2).rounded(),
            headIndent: (points * 1.65).rounded()
        )

        let headingLevels: [Heading] = (1...6).map { level in
            let factor: CGFloat = switch level {
            case 1: 1.8
            case 2: 1.48
            case 3: 1.22
            default: 1.10
            }
            let hSize = (points * factor).rounded()
            let font = NSFont.systemFont(ofSize: hSize, weight: .semibold)
            let bold = manager.convert(font, toHaveTrait: .boldFontMask)
            let italic = manager.convert(font, toHaveTrait: .italicFontMask)
            let boldItalic = manager.convert(bold, toHaveTrait: .italicFontMask)
            let lineHeight = metrics.defaultLineHeight(for: font)
            let baseline = metrics.defaultBaselineOffset(for: font)
            let paragraph = Self.lockedParagraph(
                lineHeight: lineHeight, lineSpacing: 3, spacingBefore: 6, spacingAfter: 3
            )
            return Heading(
                font: font, bold: bold, italic: italic, boldItalic: boldItalic,
                paragraph: paragraph, syntaxOffset: (hSize * 0.13).rounded(),
                lineHeight: lineHeight, baseline: baseline
            )
        }
        headings = headingLevels
        rhythm = MarkdownLayoutManager.LineRhythm(
            bodyLineHeight: bodyLineHeight,
            bodyBaseline: bodyBaseline,
            codeLineHeight: codeLineHeight,
            codeBaseline: codeBaseline,
            codeParagraph: codeParagraph,
            headings: headingLevels.prefix(4).map { ($0.lineHeight, $0.baseline) }
        )

        bodyAttributes = [.font: bodyFont, .foregroundColor: WorkspaceTheme.textNS, .paragraphStyle: bodyParagraph]
        sourceAttributes = [.font: codeFont, .foregroundColor: WorkspaceTheme.textNS, .paragraphStyle: codeParagraph]
        codeBlockAttributes = [.font: codeFont, .paragraphStyle: codeParagraph]
        inlineCodeAttributes = [.font: codeFont, .backgroundColor: WorkspaceTheme.accentNS.withAlphaComponent(0.10)]
        markupAttributes = [.foregroundColor: WorkspaceTheme.mutedNS.withAlphaComponent(0.82), .font: markupFont]
        highlightBackground = NSColor.systemYellow.withAlphaComponent(0.30)
        tableStripeBackground = WorkspaceTheme.accentNS.withAlphaComponent(0.065)
        tableRuleColor = WorkspaceTheme.mutedNS.withAlphaComponent(0.65)
        tablePipeAttributes = [.font: bodyFont, .foregroundColor: tableRuleColor]
        tableSeparatorAttributes = [.foregroundColor: tableRuleColor, .strikethroughColor: tableRuleColor,
                                    .strikethroughStyle: NSUnderlineStyle.single.rawValue]
    }

    private static func lockedParagraph(
        lineHeight: CGFloat,
        lineSpacing: CGFloat,
        spacingBefore: CGFloat = 0,
        spacingAfter: CGFloat = 0,
        firstLineHeadIndent: CGFloat = 0,
        headIndent: CGFloat = 0
    ) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        style.lineSpacing = lineSpacing
        style.paragraphSpacingBefore = spacingBefore
        style.paragraphSpacing = spacingAfter
        style.firstLineHeadIndent = firstLineHeadIndent
        style.headIndent = headIndent
        return style.copy() as! NSParagraphStyle
    }

    @MainActor private static var typographyCache: [Int: EditorTypography] = [:]
    @MainActor private static var listParagraphCache: [Int: [Int: NSParagraphStyle]] = [:]
    @MainActor private static var listPrefixWidthCache: [Int: [String: CGFloat]] = [:]

    @MainActor static func cached(_ requested: Int) -> EditorTypography {
        let clamped = min(max(requested, sizes.lowerBound), sizes.upperBound)
        if let existing = typographyCache[clamped] { return existing }
        let created = EditorTypography(clamped)
        typographyCache[clamped] = created
        return created
    }

    @MainActor func listParagraph(headIndent width: CGFloat) -> NSParagraphStyle {
        let rounded = Int(min(width.rounded(.up), 150))
        if let cached = Self.listParagraphCache[size]?[rounded] { return cached }
        let paragraph = bodyParagraph.mutableCopy() as! NSMutableParagraphStyle
        paragraph.headIndent = CGFloat(rounded)
        let immutable = paragraph.copy() as! NSParagraphStyle
        Self.listParagraphCache[size, default: [:]][rounded] = immutable
        return immutable
    }

    @MainActor func listParagraph(
        for prefix: String, taskMarkerLength: Int, measure: () -> CGFloat
    ) -> NSParagraphStyle {
        let key = taskMarkerLength > 0 ? "\(taskMarkerLength):\(prefix)" : prefix
        if let cachedWidth = Self.listPrefixWidthCache[size]?[key] {
            return listParagraph(headIndent: cachedWidth)
        }
        let width = measure()
        if (Self.listPrefixWidthCache[size]?.count ?? 0) < 256 {
            Self.listPrefixWidthCache[size, default: [:]][key] = width
        }
        return listParagraph(headIndent: width)
    }

    var width: CGFloat { Self.width(for: size) }
    static func width(for size: Int) -> CGFloat { min(860, max(600, CGFloat(size) * 40)) }

    private func heading(_ level: Int) -> Heading {
        headings[min(max(level, 1), 6) - 1]
    }

    func headingFont(_ level: Int) -> NSFont { heading(level).font }
    func headingParagraph(_ level: Int) -> NSParagraphStyle { heading(level).paragraph }
    func headingSyntaxOffset(_ level: Int) -> CGFloat { heading(level).syntaxOffset }

    func headingFont(forLineHeight lineHeight: CGFloat) -> NSFont? {
        headings.first(where: { $0.lineHeight == lineHeight })?.font
    }

    func isStandardFont(_ font: NSFont) -> Bool {
        font == bodyFont || font == boldFont || font == italicFont || font == boldItalicFont
            || font == semiboldFont || font == semiboldItalicFont || font == codeFont
            || headings.contains { $0.font == font || $0.bold == font || $0.italic == font || $0.boldItalic == font }
    }

    func addingTrait(_ trait: NSFontTraitMask, to font: NSFont) -> NSFont {
        if font == bodyFont { return trait == .boldFontMask ? boldFont : italicFont }
        if font == boldFont { return trait == .italicFontMask ? boldItalicFont : boldFont }
        if font == italicFont { return trait == .boldFontMask ? boldItalicFont : italicFont }
        if font == boldItalicFont { return boldItalicFont }
        if font == semiboldFont { return trait == .italicFontMask ? semiboldItalicFont : boldFont }
        if font == semiboldItalicFont { return trait == .boldFontMask ? boldItalicFont : semiboldItalicFont }
        for h in headings {
            if font == h.font { return trait == .boldFontMask ? h.bold : h.italic }
            if font == h.bold { return trait == .italicFontMask ? h.boldItalic : h.bold }
            if font == h.italic { return trait == .boldFontMask ? h.boldItalic : h.italic }
            if font == h.boldItalic { return h.boldItalic }
        }
        return NSFontManager.shared.convert(font, toHaveTrait: trait)
    }
}
