from collections.abc import Iterable

class A:
    def hit(self): return 'A'
class B:
    def hit(self): return 'B'

def run(item: A, values: Iterable[B]):
    try:
        for item in values:
            pass
    except ValueError:
        return item.hit()

def run_destructured(item: A, values: Iterable[tuple[B, B]]):
    try:
        for item, another in values:
            pass
    except ValueError:
        return item.hit()

def run_early_exit(item: A, replacement: B, values: Iterable[B]):
    try:
        for _ in values:
            item = replacement
            break
    except ValueError:
        return item.hit()

def loop_body(values: Iterable[B]):
    for item in values:
        item.hit()

def failing_source():
    yield B()
    raise ValueError('subsequent next')

def initial_failure():
    raise ValueError('initial next')
    yield B()

def failing_tuples():
    yield B(), B()
    raise ValueError('subsequent next')
