function settle(order, ledger) {
  if (order.cancelled) {
    ledger.note("cancelled");
  }
  const total = order.total;
  ledger.record(total);
  return total;
}
