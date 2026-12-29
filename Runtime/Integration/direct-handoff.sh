#!/usr/bin/env bash
# macOS with Apple container and a locally built Linux ARM64 runtime archive.
# This test uses a scripted ACP process. No provider login or relay is needed.
set -euo pipefail
archive=${1:?path to a trusted local linux-arm64.tar.gz}
scratch=$(mktemp -d "${TMPDIR:?}/rxcode-handoff.XXXXXX")
exchange=$scratch/exchange
fixture=$scratch/fixture
mkdir "$exchange" "$fixture"
cleanup() {
    if [[ -n ${pid:-} ]]; then
        touch "$exchange/end"
        wait "$pid" || true
    fi
    rm -rf "$scratch"
}
trap cleanup EXIT
tar -xzf "$archive" -C "$fixture" rxcode rxcode-service VERSION
cat > "$fixture/opencode" <<'ACP'
#!/bin/sh
set -eu
[ "$1" = acp ]
rpc_reply() {
    number=${1#*'"id":'}
    number=${number%%[!0-9]*}
    test -n "$number" || exit 91
    printf '{"id":%s,"%s":%s}\n' "$number" "${3:-result}" "$2"
}
read -r init
rpc_reply "$init" '{}'
read -r session
if [ -e proof.txt ]; then
    case "$session" in *project-session*) ;; *) exit 2 ;; esac
fi
rpc_reply "$session" '{"sessionId":"project-session"}'
read -r prompt
echo '{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Working"}}}}'
echo '{"method":"session/request_permission","id":22,"params":{"toolCall":{"title":"Edit test"},"options":[{"kind":"allow_once","optionId":"once"}]}}'
read -r reply
case "$reply" in *once*) echo approved >> proof.txt ;; *) exit 3 ;; esac
rpc_reply "$prompt" '{"stopReason":"end_turn"}'
ACP
chmod 755 "$fixture/opencode"

cd "$(dirname "$0")/../.."
container run --rm --platform linux/arm64 --no-dns \
    -p 127.0.0.1:38151:38151 -v "$fixture:/fixture:ro" -v "$exchange:/exchange" \
    -e HOME=/work-home -e RXCODE_RELAY= -e RXCODE_DIRECT=http://runtime:38151/runtime \
    swift:6.2-jammy bash -ec '
    export PATH=/fixture:$PATH
    git init -q "$HOME/.local/share/rxcode/workspaces/demo"
    start_runtime() {
        rxcode serve &
        server=$!
        for i in {1..100}; do
            if rxcode identity >/dev/null 2>&1; then return; fi
            kill -0 "$server"
            sleep 0.1
        done
        exit 1
    }
    start_runtime
    for i in {1..360}; do
        if [ -e /exchange/end ]; then exit 0; fi
        if [ ! -e /exchange/paired ] && [ -s /exchange/public ] && [ -s /exchange/phone ]; then
            rxcode bootstrap "$(cat /exchange/public)" "$(cat /proc/sys/kernel/random/uuid)" > /exchange/result
            rxcode bootstrap "$(cat /exchange/phone)" "$(cat /proc/sys/kernel/random/uuid)" >/dev/null
            mv /exchange/result /exchange/paired
        fi
        if [ -e /exchange/restart ] && [ ! -e /exchange/restarted ]; then
            kill "$server"
            wait "$server" || true
            start_runtime
            touch /exchange/restarted
        fi
        sleep 0.5
    done
    exit 1' &
pid=$!
RXCODE_DIRECT_HANDOFF="$exchange" swift test --package-path Runtime \
    --scratch-path "${SWIFT_SCRATCH_PATH:-$scratch/build}" --filter directProjectHandoff
