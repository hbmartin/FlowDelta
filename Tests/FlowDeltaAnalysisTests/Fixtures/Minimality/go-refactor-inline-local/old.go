package pricing

func Discounted(price, rate float64) float64 {
	discount := price * rate
	return price - discount
}
