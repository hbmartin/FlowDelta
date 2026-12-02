func accumulate(readings: [Double], scale: Double) -> Double {
    var total = 0.0
    for reading in readings {
        total = total + reading * scale
    }
    return total
}
