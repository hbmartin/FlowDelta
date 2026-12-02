export function lineTotal(item: Item, taxRate: number): number {
  return item.price * item.quantity * (1 + taxRate);
}
