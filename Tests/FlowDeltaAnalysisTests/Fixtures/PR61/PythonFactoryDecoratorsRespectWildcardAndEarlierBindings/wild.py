from helpers import *
class Product:
    def save(self): return 'product'
class Factory:
    @classmethod
    def plain(cls) -> Product: return Product()
