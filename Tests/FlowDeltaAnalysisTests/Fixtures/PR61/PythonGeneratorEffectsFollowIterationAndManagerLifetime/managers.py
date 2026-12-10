from contextlib import contextmanager, asynccontextmanager

class A:
    def hit(self): return 'A'
class B:
    def hit(self): return 'B'
current = None

@contextmanager
def entry():
    global current
    current = B()
    yield

@asynccontextmanager
async def async_entry():
    global current
    current = B()
    yield

@contextmanager
def cleanup():
    global current
    try:
        yield
    finally:
        current = B()

def saved_manager():
    global current
    manager = entry()
    current = A()
    with manager:
        return current.hit()

async def saved_async_manager():
    global current
    manager = async_entry()
    current = A()
    async with manager:
        return current.hit()

def never_entered():
    global current
    current = A()
    manager = entry()
    return current.hit()

def direct_manager():
    global current
    current = A()
    with entry():
        return current.hit()

def after_cleanup():
    global current
    with cleanup():
        current = A()
    return current.hit()

def inside_cleanup():
    global current
    current = A()
    with cleanup():
        return current.hit()

def after_cleanup_precise():
    global current
    original = A()
    with cleanup():
        current = original
    return current.hit()
