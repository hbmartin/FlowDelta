from models import Pool
def annotated_alias(): return Pool().acquire().close()
