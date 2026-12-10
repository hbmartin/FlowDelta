class Slow { charge() { return 'Slow'; } }
class Fast { charge() { return 'Fast'; } }
async function nestedForAwait(xs) {
    let item = new Slow();
    async function outer() {
        async function never() { for await (const unused of xs) {} }
        item = new Fast();
    }
    void outer();
    item = new Slow();
    await 0;
    return item.charge();
}
async function emptyForAwait() {
    let item = new Slow();
    async function outer() {
        try { for await (const unused of []) {} } catch { return; }
        item = new Fast();
    }
    await outer();
    return item.charge();
}
async function makeReturnLogical() {
   let item = new Slow();
   function* gen() { item = new Fast(); yield 0; }
   function make() { return gen() || null; }
   const it = make();
   it.next();
   return item.charge();
}
async function makeReturnLogicalAnd() {
   let item = new Slow();
   function* gen() { item = new Fast(); yield 0; }
   function make() { return true && gen(); }
   const it = make();
   it.next();
   return item.charge();
}
function cleanupFactory() {
   let item = new Slow();
   function* gen() { item = new Fast(); yield 0; }
   function cleanup() {}
   function make() { try { return gen(); } finally { cleanup(); } }
   const it = make();
   it.next();
   return item.charge();
}
function cleanupLocalFactory() {
   let item = new Slow();
   function* gen() { item = new Fast(); yield 0; }
   function cleanup() {}
   function make() { const created = gen(); try { return created; } finally { cleanup(); } }
   const it = make();
   it.next();
   return item.charge();
}
