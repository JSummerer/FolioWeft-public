import simd

/// Leave space around the busiest files before placing their satellites.
/// Called on the layout worker for a fresh map or a Cloud, never per frame.
struct GraphRegion {
    let id: Int
    var center: SIMD2<Double>
    let radius: Double

    // The pairwise pass stays bounded even on a vault full of hubs. Keep
    // the initial order for ties so two opens make the same small shifts.
    static func spaced(_ regions: [Self]) -> [Self] {
        var result = Array(regions.sorted { $0.radius > $1.radius }.prefix(96))
        guard result.count > 1 else { return result }
        for _ in 0..<12 {
            var moved = false
            for i in result.indices {
                for j in 0..<i {
                    let delta = result[j].center - result[i].center
                    let gap = simd_length(delta)
                    let overlap = result[j].radius + result[i].radius - gap
                    guard overlap > 0.0001 else { continue }
                    // Saved positions can coincide. A fixed direction breaks the tie.
                    let direction = gap > 0 ? delta / gap : SIMD2<Double>(1, 0)
                    let shift = direction * (0.46 * overlap)
                    result[i].center -= shift
                    result[j].center += shift
                    moved = true
                }
            }
            if !moved { break }
        }
        return result
    }
}
