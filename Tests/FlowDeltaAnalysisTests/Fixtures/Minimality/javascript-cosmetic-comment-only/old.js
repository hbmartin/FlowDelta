function formatPrice(cents, currency) {
  const units = Math.floor(cents / 100);
  const rest = cents % 100;
  return currency + units + "." + String(rest).padStart(2, "0");
}
