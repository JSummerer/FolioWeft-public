/// Measure actual encoded sizes. The empty envelope must fit before any items can be returned.
func longestFittingPrefix(upTo count: Int, overflow: any Error, fits: (Int) throws -> Bool) throws -> Int {
    guard try fits(0) else { throw overflow }
    var lower = 0
    var upper = count
    while lower < upper {
        let middle = lower + (upper - lower + 1) / 2
        if try fits(middle) {
            lower = middle
        } else {
            upper = middle - 1
        }
    }
    return lower
}
