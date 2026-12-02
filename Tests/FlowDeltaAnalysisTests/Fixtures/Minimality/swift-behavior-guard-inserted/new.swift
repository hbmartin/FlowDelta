func average(of values: [Double]) -> Double {
    guard !values.isEmpty else {
        return 0
    }
    let total = values.reduce(0, +)
    let count = Double(values.count)
    return total / count
}
