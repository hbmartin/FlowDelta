package sum

func Prefix(values []int, n int) int {
	total := 0
	for i := 0; i < n; i++ {
		total += values[i]
	}
	return total
}
