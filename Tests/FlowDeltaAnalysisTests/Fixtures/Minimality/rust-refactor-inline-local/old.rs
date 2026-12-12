pub fn discounted(price: f64, rate: f64) -> f64 {
    let discount = price * rate;
    price - discount
}
