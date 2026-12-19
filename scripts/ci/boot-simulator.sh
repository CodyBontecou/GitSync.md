#!/usr/bin/env bash
# Picks an iPhone simulator from the newest installed iOS runtime, writes its
# UDID to "$1", and boots it. CI runs this in the background while the app
# compiles; the test step waits for the UDID file and `simctl bootstatus`.
#
# Newest runtime on purpose: the iOS 26.2 simruntime libswift_Concurrency.dylib
# aborts with "pointer being freed was not allocated" during TaskLocal scope
# teardown on task deinit; newer runtimes are unaffected.
set -euo pipefail

UDID_FILE="${1:?usage: boot-simulator.sh <udid-file>}"

xcrun simctl shutdown all || true

SIMULATOR_UDID="$(xcrun simctl list devices available | python3 -c '
import sys
best = None
runtime = None
for line in sys.stdin:
    stripped = line.strip()
    if stripped.startswith("--") and "iOS" in stripped and stripped.endswith("--"):
        parts = stripped.strip("- ").split()
        runtime = tuple(int(x) for x in parts[-1].split("."))
        continue
    if runtime and "iPhone" in line and "(" in line and ")" in line:
        udid = line[line.find("(") + 1 : line.find(")")]
        if len(udid) == 36 and (best is None or runtime > best[0]):
            best = (runtime, udid)
if best:
    print(best[1])
')"

if [ -z "$SIMULATOR_UDID" ]; then
  echo "No available iPhone simulator found" >&2
  exit 1
fi

echo "Selected simulator: $SIMULATOR_UDID"
# Write atomically so a reader never sees a partial UDID.
printf '%s\n' "$SIMULATOR_UDID" > "$UDID_FILE.tmp"
mv "$UDID_FILE.tmp" "$UDID_FILE"

xcrun simctl boot "$SIMULATOR_UDID" || true
