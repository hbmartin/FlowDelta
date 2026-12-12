pub fn area(width: f64, height: f64) -> f64 {
    // The drawable area, before the border.
    let scaled = width * height;
    let total = scaled + /* border */ margin(width, height,);
    total
}
