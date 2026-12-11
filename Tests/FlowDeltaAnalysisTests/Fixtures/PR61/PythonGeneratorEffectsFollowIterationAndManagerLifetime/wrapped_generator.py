import functools
class A:
    def hit(self): return 'A'
class B:
    def hit(self): return 'B'
current = None

@functools.cache
def cached():
    global current
    current = B()
    yield

@functools.lru_cache(maxsize=None)
def lru_cached():
    global current
    current = B()
    yield

def identity(fn):
    return fn

@identity
def plain_wrapper():
    global current
    current = B()
    yield

def undecorated():
    global current
    current = B()
    yield

def via_cache():
    global current
    pending = cached()
    current = A()
    for _ in pending:
        pass
    return current.hit()

def via_lru():
    global current
    pending = lru_cached()
    current = A()
    for _ in pending:
        pass
    return current.hit()

def via_identity():
    global current
    pending = plain_wrapper()
    current = A()
    for _ in pending:
        pass
    return current.hit()

def via_plain():
    global current
    pending = undecorated()
    current = A()
    for _ in pending:
        pass
    return current.hit()
