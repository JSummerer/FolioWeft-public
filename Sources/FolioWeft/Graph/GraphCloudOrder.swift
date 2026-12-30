import Foundation

extension GraphCloudLens {
    /// Blend translucent markers from back to front. Keep file storage in
    /// scene order so a turn never invalidates the link mesh or its endpoints.
    static func backToFront(_ files: [Int], depths: GraphFileValues<Float>) -> [Int] {
        guard !depths.isEmpty, files.count > 1 else { return files }
        if files.count < 512 {
            return files.sorted { depths[$0] < depths[$1] }
        }

        // A stable radix sort keeps the cost linear for a whole-vault orbit.
        // Flip the sign bit for positives and reverse the bits' order of
        // magnitude for negatives. Equal depths keep their original order.
        struct Entry {
            let key: UInt32
            let file: UInt32
        }
        var entries = files.map { file in
            let bits = depths[file].bitPattern
            let key = bits & 0x8000_0000 == 0 ? bits ^ 0x8000_0000 : ~bits
            return Entry(key: key, file: UInt32(file))
        }
        var scratch = Array(repeating: entries[0], count: entries.count)
        for shift in stride(from: 0, to: 32, by: 8) {
            var offsets = [Int](repeating: 0, count: 256)
            for entry in entries { offsets[Int(entry.key >> shift & 255)] += 1 }
            var start = 0
            for i in offsets.indices {
                let count = offsets[i]
                offsets[i] = start
                start += count
            }
            for entry in entries {
                let bucket = Int(entry.key >> shift & 255)
                scratch[offsets[bucket]] = entry
                offsets[bucket] += 1
            }
            swap(&entries, &scratch)
        }
        return entries.map { Int($0.file) }
    }
}
