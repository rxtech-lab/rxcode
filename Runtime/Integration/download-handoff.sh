#!/usr/bin/env bash
# Exercise a direct download interrupted by a Linux service restart.
set -euo pipefail
archive=${1:?path to a trusted local linux-arm64.tar.gz}
scratch=$(mktemp -d "${TMPDIR:?}/rxcode-download.XXXXXX")
fixture=$scratch/fixture
exchange=$scratch/exchange
mkdir "$fixture" "$exchange"
cleanup() {
    if [[ -n ${pid:-} ]]; then
        touch "$exchange/end"
        wait "$pid" || true
    fi
    rm -rf "$scratch"
}
trap cleanup EXIT
tar -xzf "$archive" -C "$fixture" rxcode rxcode-service VERSION
cd "$(dirname "$0")/../.."
(cd relay-server && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -o "$fixture/relay" .)
# Only the container binds a wildcard address. The client uses the explicitly
# paired loopback mapping, so no connection is made to the advertised test IP.
container run --rm --platform linux/arm64 --no-dns \
    -p 127.0.0.1:38151:38151 -p 127.0.0.1:38152:38152 \
    -v "$fixture:/fixture:ro" -v "$exchange:/exchange" \
    -e HOME=/work-home -e RXCODE_RELAY=ws://127.0.0.1:38152/ws \
    -e RXCODE_DOWNLOAD_IP=1.1.1.1 swift:6.2-jammy bash -ec '
    export PATH=/fixture:$PATH
    folder=$HOME/.local/share/rxcode/workspaces/demo
    mkdir -p "$folder"
    truncate -s 25M "$folder/archive"
    printf "\007" >> "$folder/archive"
    relay -addr :38152 &
    sleep 1
    rxcode serve &
    server=$!
    for i in {1..600}; do
        if [ -e /exchange/end ]; then exit 0; fi
        if [ ! -e /exchange/paired ] && [ -s /exchange/public ] && rxcode identity >/dev/null 2>&1; then
            rxcode bootstrap "$(cat /exchange/public)" "$(cat /proc/sys/kernel/random/uuid)" > /exchange/result
            mv /exchange/result /exchange/paired
        fi
        if [ -e /exchange/restart ] && [ ! -e /exchange/restarted ]; then
            kill "$server"
            wait "$server" || true
            RXCODE_DOWNLOAD_IP= rxcode serve &
            server=$!
            sleep 1
            rxcode identity >/dev/null
            touch /exchange/restarted
        fi
        sleep 0.25
    done
    exit 1' &
pid=$!
RXCODE_DOWNLOAD_HANDOFF="$exchange" swift test --package-path Packages --filter linuxDownloadHandoff
