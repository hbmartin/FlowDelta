func frame(for index: Int, width: Double, spacing: Double) -> Double {
    let offset = Double(index) * (width + spacing)
    let clamped = max(offset, 0)
    return clamped + spacing / 2
}
