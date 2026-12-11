class Slow { charge() {} }
class Fast { charge() {} }
async function nestedUncertain(flag) {
  let item = new Slow();
  async function* gen() { { yield 0; item = new Fast(); yield 1; } }
  const it = gen();
  if (flag) await it.next();
  item = new Slow();
  void it.next();
  return item.charge();
}
async function nestedSettled() {
  let item = new Slow();
  async function* gen() { { yield 0; item = new Fast(); yield 1; } }
  const it = gen();
  void it.next();
  await 0;
  await 0;
  item = new Slow();
  void it.next();
  return item.charge();
}
async function topLevelSettled() {
  let item = new Slow();
  async function* gen() { yield 0; item = new Fast(); yield 1; }
  const it = gen();
  void it.next();
  await 0;
  await 0;
  item = new Slow();
  void it.next();
  return item.charge();
}
