class A:
    def hit(self): return 'A'
class B:
    def hit(self): return 'B'
current = None

def swap():
    global current
    current = B()

def ignore(fn):
    pass

def invoke(fn):
    fn()

def unknown_callable(flag, action):
    global current
    current = A()
    if flag:
        action = ignore
    action(swap)
    return current.hit()

def unknown_else(flag, action):
    global current
    current = A()
    if flag:
        def action(fn):
            pass
    action(swap)
    return current.hit()

def known_callable():
    global current
    current = A()
    action = ignore
    action(swap)
    return current.hit()
