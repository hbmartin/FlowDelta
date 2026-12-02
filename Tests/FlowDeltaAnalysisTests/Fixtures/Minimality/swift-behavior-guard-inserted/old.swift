func average(of values: [Double]) -> Double {
    let total = values.reduce(0, +)
    let count = Double(values.count)
    return total / count
}
