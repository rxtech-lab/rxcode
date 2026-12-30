#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

os=$(uname -s)
host=$(uname -m)
if [[ "$host" == aarch64 ]]; then host=arm64; fi
arch=${ARCH:-$host}
case "$arch" in
    x86_64) platform=linux/amd64 ;;
    arm64) platform=linux/arm64 ;;
    *) echo "Use ARCH=arm64 or ARCH=x86_64." >&2; exit 2 ;;
esac

engine=${ENGINE:-}
if [[ -z "$engine" ]]; then
    if [[ "$os" == Linux && "$arch" == "$host" ]] && command -v swift >/dev/null && command -v go >/dev/null; then
        engine=native
    elif command -v container >/dev/null; then
        engine=container
    else
        engine=docker
    fi
fi

version=${VERSION:-0.0.0-local.$(date +%s)}
archive="rxcode-runtime-$version-linux-$arch.tar.gz"
if [[ "$engine" == native && "$os" == Linux && "$arch" == "$host" ]]; then
    bash ci/package.sh --local "$version"
elif [[ "$engine" == container || "$engine" == docker ]] && command -v "$engine" >/dev/null; then
    options=(--platform "$platform" --file ci/Containerfile)
    if [[ "$engine" == container ]]; then
        container list >/dev/null 2>&1 || container system start
        options+=(--cpus 6 --memory 8G)
    fi
    mkdir -p dist
    stage=$(mktemp -d dist/.build-XXXXXX)
    trap 'rm -rf "$stage"' EXIT
    "$engine" build "${options[@]}" \
        --build-arg "VERSION=$version" --output "type=local,dest=$stage/export" .
    # Apple container exports into a platform subdirectory, Docker can export directly.
    output="$stage/export/linux_${platform#linux/}"
    if [[ ! -d "$output" ]]; then output=$stage/export; fi
    mv "$output/$archive" dist/
else
    echo "Start Apple container or Docker, or run on Linux with Swift 6.2 and Go 1.24." >&2
    exit 2
fi
test -s "dist/$archive"
echo "Local runtime archive: $PWD/dist/$archive"
