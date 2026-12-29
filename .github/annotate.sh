#!/bin/bash
# Runs a command and, if it fails, shows the end of its output as an
# annotation on the run, so that the reason is visible without the full log.
set -uo pipefail
log=$(mktemp)
"$@" 2>&1 | tee "$log"
status=${PIPESTATUS[0]}
if [ "$status" -ne 0 ]; then
  text=$(tail -c 3500 "$log" | sed 's/%/%25/g; s/$/%0A/' | tr -d '\r\n')
  echo "::error title=$1 failed::$text"
fi
exit "$status"
