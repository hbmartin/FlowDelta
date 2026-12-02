export function remaining(used: number, limit: number): number {
  if (used > limit) {
    return 0;
  }
  const left = limit - used;
  return left;
}
