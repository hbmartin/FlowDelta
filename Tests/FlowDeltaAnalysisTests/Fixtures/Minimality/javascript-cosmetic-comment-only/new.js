function formatPrice(cents, currency) {
  // Whole units of the currency.
  const units = Math.floor(cents / 100);
  /* The remaining cents. */
  const rest = cents % 100;
  return currency + units + "." + String(rest).padStart(2, "0");
}
