#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ ${1:-} == --local ]]; then
    version=${2:?local version required}
    [[ ${#version} -le 63 && "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+-local(\.[0-9]+)?$ ]] || {
        echo "Use VERSION=x.y.z-local or x.y.z-local.<number> with at most 63 characters." >&2
        exit 2
    }
else
    version=${1:?version required}
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
fi
case "$(uname -m)" in
    x86_64) architecture=x86_64 ;;
    aarch64) architecture=arm64 ;;
    *) exit 2 ;;
esac

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
# The archive carries VERSION. Container builds may lack access to the checkout's Git metadata.
(cd service && go test ./... && CGO_ENABLED=0 go build -buildvcs=false -trimpath -o "$stage/rxcode-service" .)

# Swift's process tests can crash in FileHandle under CPU emulation. Keep
# the executable self-check and service startup check on every architecture.
if [[ $1 == --local && ${BUILDARCH:-} != "${TARGETARCH:-}" ]]; then
    echo "Cross-building for $architecture. Run the Swift test suite on a native host."
else
    RXCODE_TEST_SERVICE="$stage/rxcode-service" swift test
fi
swift build -c release --static-swift-stdlib
cp .build/release/rxcode "$stage/"
printf '%s\n' "$version" > "$stage/VERSION"
"$stage/rxcode" self-check
export HOME="$stage/home" RXCODE_RELAY=""
mkdir -p "$HOME"
"$stage/rxcode" serve &
pid=$!
trap 'kill "$pid" || true; rm -rf "$stage"' EXIT
for _ in {1..30}; do
    if [[ -S "$HOME/.local/share/rxcode/admin.sock" ]]; then break; fi
    sleep 1
done
"$stage/rxcode" status | grep -F "$architecture"
mkdir -p dist
tar -czf "dist/rxcode-runtime-$version-linux-$architecture.tar.gz" -C "$stage" VERSION rxcode rxcode-service
