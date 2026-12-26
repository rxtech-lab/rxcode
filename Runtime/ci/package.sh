#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
version=${1:?version required}
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
case "$(uname -m)" in
    x86_64) architecture=x86_64 ;;
    aarch64) architecture=arm64 ;;
    *) exit 2 ;;
esac

swift test
swift build -c release --static-swift-stdlib
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
cp .build/release/rxcode "$stage/"
(cd service && go test ./... && CGO_ENABLED=0 go build -trimpath -o "$stage/rxcode-service" .)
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
