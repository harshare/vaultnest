#!/bin/bash
# Runs a command and, if it fails or takes longer than LIMIT seconds, shows the
# end of its output as an annotation on the run, so that the reason is visible
# without the full log.
set -uo pipefail
log=$(mktemp)
"$@" > >(tee "$log") 2>&1 &
pid=$!
if [ -n "${LIMIT:-}" ]; then
  (
    sleep "$LIMIT"
    echo "Took longer than $LIMIT seconds." >> "$log"
    # Where the app is stuck, if it runs in a simulator on this computer.
    app=$(pgrep -x Runner | head -1)
    [ -n "$app" ] && sample "$app" 2 2>/dev/null | grep -A45 'Call graph' | cut -c1-160 >> "$log"
    kill "$pid"
  ) &
  watch=$!
fi
wait "$pid"
status=$?
if [ -n "${LIMIT:-}" ]; then
  # Left to finish by itself if it is what stopped the command.
  [ "$status" -lt 128 ] && kill "$watch" 2>/dev/null
fi
if [ "$status" -ne 0 ]; then
  text=$(tail -c 3500 "$log" | sed 's/%/%25/g; s/$/%0A/' | tr -d '\r\n')
  echo "::error title=$1 failed::$text"
fi
exit "$status"
