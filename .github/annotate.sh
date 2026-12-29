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
    # What a simulator on this computer shows: made-up test data only.
    if [ -n "${SIMULATOR:-}" ]; then
      picture=$(mktemp -d)
      xcrun simctl io "$SIMULATOR" screenshot "$picture/a.png" 2>/dev/null
      sips -Z 260 -s format jpeg -s formatOptions 20 "$picture/a.png" --out "$picture/a.jpg" >/dev/null
      echo "::notice title=screen::$(base64 -i "$picture/a.jpg")"
    fi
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
