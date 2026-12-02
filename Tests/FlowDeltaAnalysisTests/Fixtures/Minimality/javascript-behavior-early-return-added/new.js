function settle(order, ledger) {
  if (order.cancelled) {
    ledger.note("cancelled");
    return 0;
  }
  const total = order.total;
  ledger.record(total);
  return total;
}
