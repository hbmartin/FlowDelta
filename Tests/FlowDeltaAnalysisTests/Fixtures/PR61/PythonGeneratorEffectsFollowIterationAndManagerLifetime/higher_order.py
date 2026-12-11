class A:
    def hit(self): return 'A'
class B:
    def hit(self): return 'B'
current = None
saved = []

def mutate():
    global current
    current = B()

def save(xs):
    saved.append(xs)

def uses_shadowed_builtin(g, list):
    list(g)

def uses_shadowed_builtin_default(g, list=save):
    list(g)

def drain():
    for g in saved:
        list(g)

def callback_shadow():
    global current
    current = A()
    p = (effect() for _ in [1])
    uses_shadowed_builtin(p, save)
    effect = mutate
    drain()
    return current.hit()

def default_shadow():
    global current
    current = A()
    p = (effect() for _ in [1])
    uses_shadowed_builtin_default(p)
    effect = mutate
    drain()
    return current.hit()
