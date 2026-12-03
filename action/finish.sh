#!/bin/bash

# Ends the FlowDelta action with flowdelta's exit status, after the summary, comment and SARIF upload: 0 ok, 1 an
# error, 2 a fail-on condition holds, 64 a usage error.
#
# Environment: FLOWDELTA_EXIT_CODE.

set -euo pipefail

status=${FLOWDELTA_EXIT_CODE:-}
[[ $status =~ ^[0-9]+$ ]] || { echo "::error::flowdelta did not report an exit status." >&2; exit 1; }
case "$status" in
    0) ;;
    2) echo "::error::A FlowDelta fail-on condition holds; flowdelta's standard error above names it." >&2 ;;
    64) echo "::error::flowdelta rejected its arguments (exit status 64)." >&2 ;;
    *) echo "::error::flowdelta failed with exit status $status." >&2 ;;
esac
exit "$status"
