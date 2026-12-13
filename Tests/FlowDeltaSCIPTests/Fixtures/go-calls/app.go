package app

import s "example.com/flowdelta-fixture/store"

func Run(n int) int {
	return s.Pick[int](n + 1)
}
