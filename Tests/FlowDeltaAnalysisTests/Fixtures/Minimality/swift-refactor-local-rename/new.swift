func summarize(values: [Int], limit: Int) -> String {
    let itemCount = values.count
    let label = "items: " + String(itemCount)
    if itemCount > limit {
        return label + " (over limit)"
    }
    return label
}
