struct Payload {}
protocol Q { func work() }
typealias Void
    = Payload
extension Q { func work() -> Void { Payload() } }
func multiline(_ q: any Q) -> Void { q.work() }
