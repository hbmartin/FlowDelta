pub fn area(width: f64, height: f64) -> f64 {
    let scaled=width*height;
    let total=scaled+margin(width,height);
    total
}
