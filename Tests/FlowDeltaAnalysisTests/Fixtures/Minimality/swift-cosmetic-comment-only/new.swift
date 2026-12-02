func retryDelay(attempt: Int, base: Double) -> Double {
    // Cap the exponent so the delay stays bounded.
    let factor = Double(1 << min(attempt, 6))
    /* Spread retries out a little. */
    let jitter = base * 0.1
    return base * factor + jitter
}
