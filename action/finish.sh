#!/bin/bash

# Ends the FlowDelta action. It runs whatever happened before, records the action's `exit-code` output and exits
# with it:
# - 64 when an input is invalid (the validate step failed);
# - 1 when flowdelta could not be installed;
# - the analyze step's recorded status when it failed: 64 for an invalid input, 1 for a checkout it cannot analyze;
# - otherwise flowdelta's status, 0 ok, 1 an error, 2 a fail-on condition holds or 64 a usage error, except that
#   writing the step summary, commenting or uploading SARIF failing after a clean analysis makes it 1.
# The failed step has reported its own error; this step only reports the status. Written for bash 3.2.
#
# Environment: the outcome (success, failure, cancelled or skipped) of each step, FLOWDELTA_VALIDATE_OUTCOME,
# FLOWDELTA_INSTALL_OUTCOME, FLOWDELTA_ANALYZE_OUTCOME, FLOWDELTA_SUMMARY_OUTCOME, FLOWDELTA_COMMENT_OUTCOME and
# FLOWDELTA_SARIF_OUTCOME; FLOWDELTA_ANALYZE_EXIT_CODE, the analyze step's `exit-code` output; and GITHUB_OUTPUT.

set -euo pipefail

: "${GITHUB_OUTPUT:?}"

recorded=${FLOWDELTA_ANALYZE_EXIT_CODE:-}
[[ $recorded =~ ^[0-9]+$ ]] || recorded=
message=
if [[ ${FLOWDELTA_VALIDATE_OUTCOME:-} == failure ]]; then
    status=64
elif [[ ${FLOWDELTA_VALIDATE_OUTCOME:-} != success || ${FLOWDELTA_INSTALL_OUTCOME:-} != success ]]; then
    status=1
elif [[ ${FLOWDELTA_ANALYZE_OUTCOME:-} != success ]]; then
    status=${recorded:-1}
elif [[ -z $recorded ]]; then
    status=1
    message="flowdelta did not report an exit status."
else
    status=$recorded
    failed=()
    [[ ${FLOWDELTA_SUMMARY_OUTCOME:-} != failure ]] || failed+=("writing the step summary")
    [[ ${FLOWDELTA_COMMENT_OUTCOME:-} != failure ]] || failed+=("commenting on the pull request")
    [[ ${FLOWDELTA_SARIF_OUTCOME:-} != failure ]] || failed+=("uploading SARIF")
    if [[ $status == 0 && ${#failed[@]} -gt 0 ]]; then
        status=1
        steps=${failed[0]}
        for (( index = 1; index < ${#failed[@]}; index++ )); do
            if (( index == ${#failed[@]} - 1 )); then
                steps="$steps and ${failed[index]}"
            else
                steps="$steps, ${failed[index]}"
            fi
        done
        message="flowdelta passed, but $steps failed."
    else
        case "$status" in
            0) ;;
            2) message="A FlowDelta fail-on condition holds; flowdelta's standard error above names it." ;;
            64) message="flowdelta rejected its arguments (exit status 64)." ;;
            *) message="flowdelta failed with exit status $status." ;;
        esac
    fi
fi

echo "exit-code=$status" >> "$GITHUB_OUTPUT"
if [[ -n $message ]]; then
    echo "::error::$message" >&2
fi
echo "FlowDelta exit code: $status"
exit "$status"
