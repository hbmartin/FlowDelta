package quota

func Remaining(used, limit int) int {
	if limit < used {
		return 0
	}
	left := limit - used
	return left
}
