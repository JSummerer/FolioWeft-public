// From the repository root with Xcode selected:
// swift scripts/draw-app-icon.swift .build/FolioWeft.iconset
// iconutil -c icns .build/FolioWeft.iconset -o Resources/FolioWeft.icns
import AppKit

let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
            green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
}

// The index colours below are shared across the hand-drawn sizes.
let palette: [Character: UInt32] = [
    "#": 0x19142F, "x": 0x382080, "v": 0x5D3AE8, "V": 0x8B6CFF,
    "+": 0xBAA9FF, "~": 0xE2DDFF, "w": 0xFFFCF1, "W": 0xFFFFFF,
    "m": 0x71F2CB, "s": 0x4630AD,
]

// Hand-pixelled at 64px. Periods leave the tile visible.
let book = """
.......................mm.......................
.............+.........mm.......................
......................mmmm.......++.............
.........W............mWWm.......++.............
.........W...........mmWWmm...........W.........
.......WWWWW.......mmmWWWWmmm.........W.........
.........W.......mmmWWWWWWWWmmm.....WWWWW.......
.........W.......mmmWWWWWWWWmmm.......W.........
..............++...mmmWWWWmmm.........W.........
..............++.....mmWWmm.....................
......................mWWm.....+................
.......#####..........mmmm.......########.......
......##########.......mm.......##VVVVV###......
......##WWWW#######....mm....#####Vvvvv###......
......##wwwwWWWW#####......####WW#Vvvvv###......
....####wwwwwwwwWWW###....###WWWw#Vvvvv#####....
....#+##wwwwwwwwwwwWW##..##WWwwww#Vvvvv###+#....
...##~##wvvwwwwwwwwww~####~wwwwww#Vvvvv###~##...
...##~##wvvvwwwwwwwww~+##+Wwwwwww#Vvvvv###~##...
...##~##wwvvvwwwwwwww~+##+Wwwwwww#Vvxvv###~##...
..###~##wwwvvvwwwwwww~+##+Wwwwwww#Vx#xv###~###..
..#v#+#~wwwwvvwwwwwww~+##+Wwwwwww#x###x#~#+#v#..
..#v#+#~wwwvvvwwwwwww~+##+Wwwwwww##www##~#+#v#..
..#v#+#~wwvvvwwwwwwww~+##+Wwwwwww#wwwww#~#+#v#..
..#v#+#~wvvvwwwvvvvvw~+##+Wwwwwwwww++++w~#+#v#..
..#V#+#~wvvwwwwvvvvvw~+##+Wwwww++++wwwww~#+#V#..
..#V#+#~wwwwwwwwwwwww~+##+Ww+++wwwwwwwww~#+#V#..
..#V#+#~wwwwwwwwwwwww~+##+Wwwwwwwww++++w~#+#V#..
.##V#+#~~~~~wwwwwwwww~+##+Wwwww++++w~~~~~#+#V##.
.##V########~~~~wwwww~+##+Ww+++w~~~~########V##.
.##V############~~~w~~+##+W~w~~~~###########V##.
.##V#~~~~~~~#######~~~+##+W~~~######~~~~~~~#V##.
.##V#wwwwwww~~~~####~~+##+~~####~~~~wwwwwww#V##.
.##V#+++++++wwww~~~###+##+###~~~wwww+++++++#V##.
.##V########++++www~~######~~www++++########V##.
.##VVVVVVVVV####+++ww~####~ww+++####VVVVVVVVV##.
.##VvvvvvvvvVVVV###++w~##~w++###VVVVvvvvvvvvV##.
..##########vvvvVVV##+wwww+##VVVvvvv##########..
...#############vvvVV#++++#VVvvv#############...
....s.s.s...#######vvV####Vvv#######...s.s.s....
.....s.s.ss.s.s.#####vVVVVv#####.s.s.ss.s.s.....
...........s.s.ss.s###vvvv###s.ss.s.s...........
.................s.ss######ss.s.................
...................sss####sss...................
......................ssss......................
"""

// At Finder sizes the outlines and folds get their own pixel grid.
let small = """
...........mm...........
.....W....mmmm....W.....
....WWW.mmmWWmmm.WWW....
.....W....mmmm....W.....
...........mm...........
...####..........#####..
..#wwww###....###w#Vv#..
.##wwwwwww####wwww#vv##.
.#~wvwwwww+##~wwww#vx~#.
.#~wwvwwww+##~wwww###~#.
##~wwwvwww+##~wwwwwww~##
#v~wwvwwww+##~www+++w~v#
#v~wvwwvvw+##~w++wwww~v#
#v~wwwwwww+##~wwwwwww~v#
#v######ww+##~ww######v#
#vwwwwww##w##w##wwwwwwv#
#x######ww####ww######x#
#xvvvvvv##w~~w##vvvvvvx#
.#######vv####vv#######.
........##vxxv##........
..........####..........
"""

let tiny = """
.....mm.....
....mWWm....
.....mm.....
.####..####.
#wwww##wwvw#
#wvww##wwvw#
#wwvw##wwww#
#wvww##w~~~#
.###w~~w###.
....####....
"""

func drawIcon(in context: CGContext, size: Int) {
    let grid = min(size, 64)
    let scale = CGFloat(size / grid)
    context.translateBy(x: 0, y: CGFloat(size))
    context.scaleBy(x: scale, y: -scale)

    // Keep the Mac tile smooth. The artwork inside uses whole pixels only.
    let inset: CGFloat = grid == 64 ? 5.5 : grid == 32 ? 3 : 1
    let edge = CGFloat(grid) - inset * 2
    let rect = CGRect(x: inset, y: inset, width: edge, height: edge)
    let radius = edge * 0.225
    func fillTile(_ rect: CGRect, _ shades: [UInt32]) {
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        context.saveGState()
        context.addPath(path)
        context.clip()
        let gradient = CGGradient(colorsSpace: colorSpace, colors: shades.map(color) as CFArray, locations: nil)!
        context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: rect.minY),
                                   end: CGPoint(x: 0, y: rect.maxY), options: [])
        context.restoreGState()
    }
    let bevel: CGFloat = grid == 64 ? 1 : 0
    if bevel > 0 { fillTile(rect, [0xBCAEFF, 0x7B5BFF, 0x3820A2]) }
    fillTile(rect.insetBy(dx: bevel * 0.5, dy: bevel), [0x8062FF, 0x6141EC, 0x482EC4])

    let sprite = grid == 64 ? book : grid == 32 ? small : tiny
    let rows = sprite.split(separator: "\n")
    let width = rows[0].count
    let x = (grid - width) / 2
    let y = (grid - rows.count) / 2
    context.setShouldAntialias(false)
    for (row, line) in rows.enumerated() {
        precondition(line.count == width, "Inconsistent pixel width on row \(row)")
        for (column, index) in line.enumerated() where index != "." {
            context.setFillColor(color(palette[index]!))
            context.fill(CGRect(x: x + column, y: y + row, width: 1, height: 1))
        }
    }
}

func renderPNG(size: Int) -> Data {
    let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                            bytesPerRow: 0, space: colorSpace,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    drawIcon(in: context, size: size)
    let bitmap = NSBitmapImageRep(cgImage: context.makeImage()!)
    return bitmap.representation(using: .png, properties: [:])!
}

guard CommandLine.arguments.count == 2, CommandLine.arguments[1].hasSuffix(".iconset") else {
    FileHandle.standardError.write(Data("Usage: swift scripts/draw-app-icon.swift OUTPUT.iconset\n".utf8))
    exit(EXIT_FAILURE)
}

let iconset = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try renderPNG(size: size).write(to: iconset.appendingPathComponent("icon_\(size)x\(size).png"))
    try renderPNG(size: size * 2).write(to: iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
