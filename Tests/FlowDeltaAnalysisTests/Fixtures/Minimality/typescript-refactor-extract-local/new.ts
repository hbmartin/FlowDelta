export function lineTotal(item: Item, taxRate: number): number {
  const subtotal = item.price * item.quantity;
  return subtotal * (1 + taxRate);
}
