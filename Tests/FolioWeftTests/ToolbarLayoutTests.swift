import Foundation
@testable import FolioWeft
import Testing

struct ToolbarLayoutTests {
    @Test func standardConfigurationIsIndependentOfAdvancedVisibilityAndOrder() {
        let standard = ToolbarLayout(width: 680, standardHidden: FormatTool.standardHidden, advanced: nil)
        #expect(standard.rows.count == 1)
        #expect(standard.rows[0].map(\.tool) == FormatTool.standard.filter {
            !FormatTool.standardHidden.split(separator: ",").contains(Substring($0.id))
        })
        var config = AdvancedLayout()
        config.show(.command(.bold), false)
        config.move(.blocks, from: IndexSet(integer: 10), to: 0)
        #expect(config.items(in: .blocks).first == .table)
        #expect(config.items(in: .text) == AdvancedLayout().items(in: .text))
        let restored = AdvancedLayout(rawValue: config.rawValue)
        #expect(restored == config)
        let layout = ToolbarLayout(width: 680, standardHidden: "undo,table", advanced: restored)
        #expect(layout.rows.count == 2)
        #expect(layout.rows[0].first?.tool == .undo)
        #expect(layout.rows[1].first?.tool == .table)
        #expect(layout.overflow == [.command(.bold)])
        let before = restored
        config.move(.blocks, from: IndexSet(integer: 99), to: -1)
        #expect(config == before)
        config.hideAll()
        let empty = ToolbarLayout(width: 680, standardHidden: "", advanced: config)
        #expect(empty.rows.joined().isEmpty)
        #expect(empty.overflow == FormatTool.advanced)
        let basic = ToolbarLayout(width: 680, standardHidden: "bold", advanced: nil)
        #expect(basic.overflow.contains(.command(.bold)))
        #expect(!basic.overflow.contains(.undo))
    }

    @Test func hidingOneToolDoesNotEvictInlineActionsForDuplicateHeadingShortcuts() {
        var config = AdvancedLayout()
        config.show(.redo, false)
        for width: CGFloat in [374, 400, 479, 510, 555] {
            let before = ToolbarLayout(width: width, standardHidden: "", advanced: AdvancedLayout())
            let after = ToolbarLayout(width: width, standardHidden: "", advanced: config)
            for style in MarkdownCommand.inline where !before.overflow.contains(.command(style)) {
                #expect(!after.overflow.contains(.command(style)))
            }
        }
    }

    @Test func onlyThePreviousUnmodifiedPresetAdoptsTheNewGroups() {
        let previous = "undo,redo,painter,clear,paragraph,h1,h2,h3,bold,italic,strike,highlight,code,"
            + "link,wiki-link,bullet,number,task,toggleTask,outdent,indent,quote,callout,table,fence,divider"
        #expect(AdvancedLayout(rawValue: previous) == AdvancedLayout())
        #expect(AdvancedLayout().rawValue.isEmpty)
        let hidden = AdvancedLayout(rawValue: previous.replacingOccurrences(of: ",bold,", with: ",-bold,"))
        #expect(hidden.items(in: .blocks).first == .command(.link))
        #expect(hidden.hidden == [.command(.bold)])
        var custom = AdvancedLayout()
        custom.move(.blocks, from: IndexSet(integersIn: 8...9), to: 0)
        #expect(custom.items(in: .blocks).first == .command(.link))
        #expect(AdvancedLayout(rawValue: custom.rawValue) == custom)
    }

    @Test func anOldOrDamagedPreferenceCannotLoseOrDuplicateActions() {
        let config = AdvancedLayout(rawValue: "undo,-bold,bold,missing,-redo,-,-redo,")
        #expect(config.hidden == [.command(.bold), .redo])
        #expect(config.order.count == FormatTool.advanced.count)
        #expect(Set(config.order) == Set(FormatTool.advanced))
        #expect(AdvancedLayout(rawValue: "") == AdvancedLayout())
        #expect(AdvancedLayout(rawValue: config.rawValue) == config)
        #expect(Set(FormatTool.advanced.map(\.id)).count == FormatTool.advanced.count)
        #expect(Set(FormatTool.standard).isSubset(of: Set(FormatTool.advanced)))
    }

    // Default and minimum Quick Edit, a split at its minimum, either side
    // of the heading breakpoint, a normal split, the journal and max zoom.
    @Test func rowsHaveMatchingDividersAndEdgesAtRealWritingWidths() {
        for width: CGFloat in [374, 404, 477.5, 478, 564, 612, 680, 860] {
            let layout = ToolbarLayout(width: width, standardHidden: "", advanced: AdvancedLayout())
            func positions(_ row: [ToolbarLayout.Slot], trailing: CGFloat) -> [CGFloat] {
                var x = ToolbarLayout.inset
                var stops: [CGFloat] = []
                for item in row {
                    if item.gap > 0 { stops.append(x + item.gap / 2) }
                    x += item.span
                }
                return stops + [x + trailing]
            }
            let top = positions(layout.rows[0], trailing: layout.moreWidth)
            let bottom = positions(layout.rows[1], trailing: 0)
            #expect(top.count == 3 && bottom.count == 3)
            #expect(zip(top, bottom).allSatisfy { abs($0 - $1) < 0.001 })
            #expect(abs((top.last ?? 0) + ToolbarLayout.inset - width) < 0.001)
            #expect(layout.overflow.isEmpty == (width >= 478))
            #expect(!layout.overflow.contains(.table))
            #expect(!layout.overflow.contains(.command(.paragraph)))
            #expect(MarkdownCommand.inline.allSatisfy { !layout.overflow.contains(.command($0)) })
        }
    }

    @Test func everyActionIsReachableAtTheMinimumWidthAndAcrossBreakpoints() {
        var reordered = AdvancedLayout()
        reordered.move(.text, from: IndexSet(integersIn: 4...8), to: 0)
        reordered.move(.blocks, from: IndexSet(integersIn: 8...10), to: 0)
        for config: AdvancedLayout? in [nil, AdvancedLayout(), reordered] {
            for width: CGFloat in [284, 374, 404, 477.5, 478, 564, 612, 680, 860] {
                let layout = ToolbarLayout(width: width, standardHidden: FormatTool.standardHidden, advanced: config)
                let all = config == nil ? FormatTool.standard : FormatTool.advanced
                let reachable = layout.rows.joined().map(\.tool) + layout.overflow
                #expect(reachable.count == all.count)
                #expect(Set(reachable) == Set(all))
                for (i, row) in layout.rows.enumerated() {
                    let reserved = 2 * ToolbarLayout.inset + (i == 0 ? layout.moreWidth : 0)
                    #expect(row.map(\.span).reduce(0, +) + reserved <= width + 0.001)
                    #expect(row.first?.gap == 0)
                    #expect(row.allSatisfy { $0.width >= 30 })
                }
                if config == AdvancedLayout(), width >= 374 {
                    #expect(layout.rows[0].map(\.tool).contains(.painter))
                    #expect(layout.rows[0].map(\.tool).contains(.command(.bold)))
                }
                if config == AdvancedLayout(), width >= 680 { #expect(layout.overflow.isEmpty) }
            }
        }
    }
}
