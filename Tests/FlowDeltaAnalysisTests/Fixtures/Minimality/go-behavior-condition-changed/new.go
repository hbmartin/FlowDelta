package retry

func Backoff(attempt int, base int) int {
	delay := base
	if attempt >= 3 {
		delay = base * 4
	}
	record(attempt, delay)
	return delay
}
