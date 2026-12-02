func settle(order: Order, ledger: Ledger) -> Int {
    if order.isCancelled {
        ledger.note("cancelled")
    }
    let total = order.total
    ledger.record(total)
    return total
}
