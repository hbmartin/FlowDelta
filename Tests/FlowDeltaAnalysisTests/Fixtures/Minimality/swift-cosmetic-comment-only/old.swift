func retryDelay(attempt: Int, base: Double) -> Double {
    let factor = Double(1 << min(attempt, 6))
    let jitter = base * 0.1
    return base * factor + jitter
}
