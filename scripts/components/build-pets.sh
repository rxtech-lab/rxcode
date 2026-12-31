#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out="${1:?Specify an absolute output directory}"
mkdir -p "$out"
work=$(mktemp -d "$out/pet-build.XXXXXX")
swiftc -O -module-cache-path "$work/modules" RxCode/Services/Components/PetPackCodec.swift scripts/components/PetPacks.swift -o "$work/packs"
"$work/packs" "$work"
python3 - "$work" "$out" "${2:-1.0.0}" <<'PY'
from pathlib import Path
from zipfile import ZipFile, ZipInfo, ZIP_STORED
import re
import sys
work, out = map(Path, sys.argv[1:3])
version = sys.argv[3]
if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', version):
    raise ValueError('Expected a three-part pack version')
for kind in ('cat', 'dog', 'robot', 'puff'):
    dest = out / f'Flowcy-{kind}-{version}.zip'
    with ZipFile(dest, 'w') as archive:
        for path in sorted((work / kind).iterdir()):
            archive.writestr(ZipInfo(path.name), path.read_bytes(), compress_type=ZIP_STORED)
    print(dest.name, dest.stat().st_size)
PY
