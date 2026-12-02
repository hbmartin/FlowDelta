func summarize(values: [Int], limit: Int) -> String {
    let size = values.count
    let label = "items: " + String(size)
    if size > limit {
        return label + " (over limit)"
    }
    return label
}
