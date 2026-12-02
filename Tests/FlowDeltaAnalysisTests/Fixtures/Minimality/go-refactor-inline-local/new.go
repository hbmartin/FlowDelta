package pricing

func Discounted(price, rate float64) float64 {
	return price - price*rate
}
