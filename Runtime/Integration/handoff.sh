#!/usr/bin/env bash
# macOS host with Docker. Supply only a disposable test directory, never a real account.
set -euo pipefail
cd "$(dirname "$0")/../.."
arch=${1:?arm64 or amd64}
case "$arch" in arm64|amd64) ;; *) exit 2 ;; esac
fixture=$(cd "${2:?path to prepared Linux binaries}" && pwd)
for file in standalone/rxcode standalone/rxcode-service bin/opencode relay; do
    test -e "$fixture/$file" || test -L "$fixture/$file"
done
exchange=$(mktemp -d)
trap 'touch "$exchange/end"; wait "$pid" || true; rm -rf "$exchange"' EXIT
docker run --rm --platform "linux/$arch" \
    -p 127.0.0.1:38151:38151 -p 127.0.0.1:38152:38152 \
    -v "$PWD/Runtime/Integration:/fixtures:ro" \
    -v "$fixture:/work:ro" -v "$exchange:/exchange" \
    -e HOME=/work-home -e RXCODE_RELAY=ws://127.0.0.1:38152/ws \
    -e RXCODE_DIRECT=http://runtime:38151/runtime swift:6.2-jammy bash -ec '
    export PATH=/work/bin:/work/standalone:$PATH OPENCODE_CONFIG=/fixtures/opencode.json
    export OPENCODE_DISABLE_AUTOUPDATE=1 OPENCODE_DISABLE_MODELS_FETCH=1
    export RXCODE_PROOF_FILE="$HOME/.local/share/rxcode/workspaces/demo/proof.txt"
    mkdir -p "$HOME"
    git init -q "$(dirname "$RXCODE_PROOF_FILE")"
    python3 /fixtures/opencode.py &
    /work/relay -addr :38152 &
    sleep 1
    rxcode serve &
    for i in {1..180}; do
        sleep 1
        if [ -e /exchange/end ]; then exit 1; fi
        if [ -s /exchange/public ] && rxcode identity >/dev/null 2>&1; then
            rxcode share 38152
            rxcode bootstrap "$(cat /exchange/public)" "$(cat /proc/sys/kernel/random/uuid)" > /exchange/result
            rxcode bootstrap "$(cat /exchange/phone)" "$(cat /proc/sys/kernel/random/uuid)" >/dev/null
            mv /exchange/result /exchange/paired
            for i in {1..100}; do
                if [ -e /exchange/end ]; then exit 0; fi
                sleep 1
            done
            exit 1
        fi
    done
    exit 1' &
pid=$!
RXCODE_HANDOFF=1 RXCODE_LIVE_EXCHANGE="$exchange" swift test --package-path Runtime --scratch-path "${SWIFT_SCRATCH_PATH:-$exchange/build}" --filter appleToLinux
