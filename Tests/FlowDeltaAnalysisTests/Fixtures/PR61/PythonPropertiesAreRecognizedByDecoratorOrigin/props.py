from functools import cached_property as computed

def cached_property(f):
    return f

class Local:
    @cached_property
    def hit(self):
        return 1

class Real:
    @computed
    def hit(self):
        return lambda: 1

class Plain:
    def hit(self):
        return 1

def local_method():
    return Local().hit()

def aliased_property():
    return Real().hit()

def plain_method():
    return Plain().hit()
