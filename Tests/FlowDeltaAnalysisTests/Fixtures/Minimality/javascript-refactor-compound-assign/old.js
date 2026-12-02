function countMatches(items, predicate) {
  let count = 0;
  for (const item of items) {
    if (predicate(item)) {
      count = count + 1;
    }
  }
  return count;
}
