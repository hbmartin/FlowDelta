from initial import Conn
from replacement import ReplacementConn
Conn = ReplacementConn
class Pool:
    def acquire(self) -> Conn: return Conn()
