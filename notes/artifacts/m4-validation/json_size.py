"""Reads JSON text from stdin without storing it and prints its size and the share of leading indentation."""

import sys

total = 0
indentation = 0
for line in sys.stdin.buffer:
    total += len(line)
    indentation += len(line) - len(line.lstrip(b" "))
print(f"{total} bytes, {indentation} bytes of indentation ({100 * indentation / max(total, 1):.1f}%)")
