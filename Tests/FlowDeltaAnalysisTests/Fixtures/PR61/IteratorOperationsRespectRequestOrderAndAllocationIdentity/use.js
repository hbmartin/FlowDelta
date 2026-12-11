class Slow { charge() {} }
class Fast { charge() {} }
async function droppingPending() {
  let item = new Slow();
  async function* gen(){ await 0; item = new Fast(); yield 0; }
  const it = gen();
  void it.next();
  await it.return();
  return item.charge();
}
async function helperReturn() {
  let item = new Slow();
  async function* gen(){ item = new Fast(); yield 0; }
  const it = gen();
  function stop(){it.return();}
  await stop();
  await it.next();
  return item.charge();
}
async function inlineReturn() {
  let item = new Slow();
  async function* gen(){ item = new Fast(); yield 0; }
  const it = gen();
  await it.return();
  await it.next();
  return item.charge();
}
async function returnInTry() {
  let item = new Slow();
  async function* gen(){ item = new Fast(); yield 0; }
  const it = gen();
  try {
    await it.return();
    await it.next();
  } catch {}
  return item.charge();
}
async function enumerateProperties() {
  let item = new Slow();
  async function* gen(){ item = new Fast(); yield 0; }
  const it = gen();
  for (const key in it) {}
  return item.charge();
}
async function closeUnstarted() {
  let item = new Slow();
  async function* gen(){ try { yield 0; } finally { item = new Fast(); } }
  const it = gen();
  await it.return();
  return item.charge();
}
async function throwUnstarted() {
  let item = new Slow();
  async function* gen(){ try { yield 0; } catch (e) { item = new Fast(); } }
  const it = gen();
  try { await it.throw('stop'); } catch {}
  return item.charge();
}
async function twoFactoryInstances() {
  let item = new Slow();
  async function* gen(cb) { cb(); yield 0; }
  function make(cb) { return gen(cb); }
  const a = make(() => { item = new Fast(); });
  const b = make(() => { item = new Slow(); });
  await a.next();
  return item.charge();
}
async function twoFactoryIndependentPositions() {
  let item = new Slow();
  async function* gen() { item = new Fast(); yield 0; }
  function make() { return gen(); }
  const a = make();
  const b = make();
  await b.return();
  await a.next();
  return item.charge();
}
