struct `Any` {}
protocol P { func hit(_ value: Any) }
extension P { func hit(_ value: `Any`) {} }
func escaped(_ p: any P, _ value: `Any`) { p.hit(value) }
