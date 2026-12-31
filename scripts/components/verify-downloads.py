#!/usr/bin/env python3
"""Check anonymous availability and the exact bytes pinned in the signed app."""
from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
from pathlib import Path
import subprocess
import json
import sys

pins = json.loads(Path("RxCode/Resources/FlowcyComponents.json").read_text())

def verify(name):
    pin = pins[name]
    asset = f"Flowcy-{name}-{pin['version']}.zip"
    digest = sha256()
    length = 0
    url = f"https://github.com/rxtech-lab/rxcode/releases/download/{pin['tag']}/{asset}"
    with subprocess.Popen(["curl", "-fsSL", "--proto", "=https", "--max-time", "240",
                           "--retry", "3", "--retry-delay", "2", url],
                          stdout=subprocess.PIPE) as download:
        while chunk := download.stdout.read(1024 * 1024):
            length += len(chunk)
            digest.update(chunk)
        if download.wait() != 0:
            raise SystemExit(f"Could not download {asset}")
    if length != pin["bytes"] or digest.hexdigest() != pin["sha256"]:
        raise SystemExit(f"Mismatch for {asset}")
    print(f"Verified {asset}, {length} bytes", flush=True)

with ThreadPoolExecutor(max_workers=3) as executor:
    list(executor.map(verify, sys.argv[1:] or sorted(pins)))
