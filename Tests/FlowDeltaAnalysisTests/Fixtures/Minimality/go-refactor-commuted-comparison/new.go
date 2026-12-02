package quota

func Remaining(used, limit int) int {
	if used > limit {
		return 0
	}
	left := limit - used
	return left
}
