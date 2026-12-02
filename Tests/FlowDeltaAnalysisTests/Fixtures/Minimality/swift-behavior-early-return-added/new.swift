func settle(order: Order, ledger: Ledger) -> Int {
    if order.isCancelled {
        ledger.note("cancelled")
        return 0
    }
    let total = order.total
    ledger.record(total)
    return total
}
