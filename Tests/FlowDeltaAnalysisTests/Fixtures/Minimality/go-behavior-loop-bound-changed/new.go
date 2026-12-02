package sum

func Prefix(values []int, n int) int {
	total := 0
	for i := 0; i < n-1; i++ {
		total += values[i]
	}
	return total
}
