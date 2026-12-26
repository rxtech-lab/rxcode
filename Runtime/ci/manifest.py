"""Sign the exact bytes consumed by RuntimeDistribution using a protected PEM."""
import hashlib
import json
import os
import re
import subprocess
import tempfile
from pathlib import Path

tag = os.environ["TAG"]
match = re.fullmatch(r"(?:runtime-)?v([0-9]+\.[0-9]+\.[0-9]+)", tag)
if not match:
    raise ValueError("Invalid release tag")
version = match[1]
channel = os.environ["CHANNEL"]
if channel not in ("stable", "preview"):
    raise ValueError("Invalid channel")
artifacts = []
for arch in ("arm64", "x86_64"):
    path = Path(f"rxcode-runtime-{version}-linux-{arch}.tar.gz")
    artifacts.append(dict(os="linux", architecture=arch, bytes=path.stat().st_size,
                          sha256=hashlib.sha256(path.read_bytes()).hexdigest(),
                          url=f"https://github.com/rxtech-lab/rxcode/releases/download/{tag}/{path.name}"))
Path("SHA256SUMS").write_text("".join(f"{a['sha256']}  {Path(a['url']).name}\n" for a in artifacts))
manifest = Path("runtime-manifest.json")
manifest.write_text(json.dumps(dict(keyID=os.environ["KEY_ID"], minimumProtocol=1,
                                    tag=tag, version=version, channel=channel, artifacts=artifacts),
                               sort_keys=True, indent=2) + "\n")
with tempfile.TemporaryDirectory() as staging:
    key = Path(staging) / "signing.pem"
    key.write_text(os.environ.pop("RUNTIME_SIGNING_KEY"))
    pub = Path(staging) / "public.pem"
    subprocess.run(["openssl", "pkey", "-in", key, "-pubout", "-out", pub], check=True)
    raw = subprocess.check_output(["openssl", "pkey", "-pubin", "-in", pub, "-outform", "DER"])
    if len(raw) != 44 or raw[:12].hex() != "302a300506032b6570032100":
        raise ValueError("Expected an Ed25519 key")
    signature = str(manifest) + ".sig"
    subprocess.run(["openssl", "pkeyutl", "-sign", "-rawin", "-inkey", key,
                    "-in", manifest, "-out", signature], check=True)
    subprocess.run(["openssl", "pkeyutl", "-verify", "-rawin", "-pubin", "-inkey", pub,
                    "-in", manifest, "-sigfile", signature], check=True)
    if Path(signature).stat().st_size != 64:
        raise ValueError("Expected an Ed25519 signature")
