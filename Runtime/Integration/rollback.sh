#!/usr/bin/env bash
# Run only in an isolated Linux container with a disposable copy of Runtime
# at /work, a Go adapter at /work/rxcode-service and the Swift toolchain.
set -euo pipefail
[[ -f /.dockerenv && $PWD == /work && -x ./rxcode-service ]]
stage=$(mktemp -d)
export RXCODE_RELAY=""
export RUNTIME_SIGNING_KEY="$(openssl genpkey -algorithm ED25519)"
trap 'if [[ -s "$stage/service.pid" ]]; then kill "$(cat "$stage/service.pid")" || true; fi; rm -rf "$stage"' EXIT
export stage
# Compile with a throwaway public key only in this temporary copy.
cp -R Package.swift Sources Tests "$stage"
cd "$stage"
python3 - <<'PY'
import os, subprocess, pathlib, base64
s = pathlib.Path('Sources/RuntimeProtocol/Distribution.swift')
raw = subprocess.check_output(['openssl', 'pkey', '-pubout', '-outform', 'der'],
                              input=os.environ['RUNTIME_SIGNING_KEY'].encode())[-32:]
pin = '["disposable": Data(base64Encoded: "' + base64.b64encode(raw).decode() + '")!]'
code = s.read_text()
start = code.index('public static let trusted: [String: Data] = ')
end = code.index('    public static var hasStableKey', start)
s.write_text(code[:start] + 'public static let trusted: [String: Data] = ' + pin + '\n' + code[end:])
PY
swift build --scratch-path /work/.build -j 4 -c release --static-swift-stdlib
mkdir bin
cp /work/.build/release/rxcode /work/rxcode-service bin/
echo 0.1.0 > bin/VERSION
arch=$(uname -m)
if [ "$arch" = aarch64 ]; then arch=arm64; fi
for version in 0.1.1 0.1.2; do
    mkdir "$version"
    (
        cd "$version"
        cp ../bin/rxcode ../bin/rxcode-service .
        echo "$version" > VERSION
        # This candidate passes self-check but its service exits immediately.
        if [[ $version == 0.1.2 ]]; then printf '#!/bin/sh\nexit 1\n' > rxcode-service; fi
        tar -czf "rxcode-runtime-$version-linux-$arch.tar.gz" VERSION rxcode rxcode-service
        # The test covers the current CPU only. A placeholder fills the other manifest entry.
        for other in arm64 x86_64; do
            if [ "$arch" != "$other" ]; then echo fixture > "rxcode-runtime-$version-linux-$other.tar.gz"; fi
        done
        TAG=runtime-v"$version" KEY_ID=disposable CHANNEL=stable python3 /source/ci/manifest.py
    )
done
unset RUNTIME_SIGNING_KEY
export HOME="$stage/account"
mkdir "$HOME"
cat > bin/systemctl <<'SCRIPT'
#!/usr/bin/env bash
set -eu
case "$2" in
    stop|restart)
        if [[ -s "$stage/service.pid" ]]; then
            kill "$(cat "$stage/service.pid")" 2>/dev/null || true
            sleep 0.5
        fi
        if [[ "$2" = restart ]]; then
            "$HOME/.local/bin/rxcode" serve </dev/null >>"$stage/serve.log" 2>&1 &
            echo $! > "$stage/service.pid"
        fi ;;
    *) exit 1 ;;
esac
SCRIPT
chmod +x bin/systemctl
export PATH="$HOME/.local/bin:$stage/bin:$PATH"
bin/rxcode install
systemctl --user restart rxcode.service
sleep 1
before=$(rxcode identity)
rxcode bootstrap "$(openssl rand -hex 32)" "$(cat /proc/sys/kernel/random/uuid)" >/dev/null
paired=$(rxcode devices)
rxcode update --from-archive "0.1.1/rxcode-runtime-0.1.1-linux-$arch.tar.gz"
rxcode status | grep -q '"version":"0.1.1"'
echo 'Activated verified update'
bad="0.1.2/rxcode-runtime-0.1.2-linux-$arch.tar.gz"
if rxcode update --from-archive "$bad"; then exit 1; fi
test -f "$HOME/.local/lib/rxcode/failed-0.1.2"
test "$(rxcode identity)" = "$before"
python3 - "$paired" "$(rxcode devices)" <<'PYTHON'
import json, sys
def devices(payload):
    return {key: set(value) for key, value in json.loads(payload)["devices"].items()}
assert devices(sys.argv[1]) == devices(sys.argv[2])
PYTHON
rxcode status | grep -q '"version":"0.1.1"'
if rxcode update --from-archive "$bad"; then exit 1; fi
grep -q 'Previously failed version' "$HOME/.local/share/rxcode/update-status"
echo 'Rollback, pairing, identity and failed-release suppression verified'
