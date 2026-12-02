package geometry

func Area(width, height float64) float64 {
	scaled := width * height
	total := scaled + /* border */ margin(width, height)
	return total
}
