import helpers as cache
class Product:
    def save(self): return 'product'
class Factory:
    @classmethod
    @cache.cache
    def make(cls) -> Product: return Product()
import functools as cache
