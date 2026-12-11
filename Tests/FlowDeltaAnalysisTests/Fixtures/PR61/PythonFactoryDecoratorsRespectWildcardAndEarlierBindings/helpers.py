class Decoy:
    def save(self): return 'decoy'
def classmethod(fn): return lambda: Decoy()
def cache(fn): return lambda cls: Decoy()
