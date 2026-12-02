export function remaining(used: number, limit: number): number {
  if (limit < used) {
    return 0;
  }
  const left = limit - used;
  return left;
}
