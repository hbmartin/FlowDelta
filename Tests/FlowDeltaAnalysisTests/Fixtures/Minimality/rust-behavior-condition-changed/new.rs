pub fn backoff(attempt: u32, base: u64) -> u64 {
    let mut delay = base;
    if attempt >= 3 {
        delay = base * 4;
    }
    record(attempt, delay);
    delay
}
