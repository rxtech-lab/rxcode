#!/usr/bin/env python3
"""Pin immutable pack versions and all native files in the code-signed app."""
import argparse
import hashlib
import json
import re
from pathlib import Path
from zipfile import ZipFile

components = ('cat', 'dog', 'puff', 'robot', 'player', 'mlx')
parser = argparse.ArgumentParser()
parser.add_argument('directory', type=Path)
parser.add_argument('--tag', required=True)
parser.add_argument('--only', nargs='+', choices=components)
parser.add_argument('--output', type=Path, default=Path('RxCode/Resources/FlowcyComponents.json'))
args = parser.parse_args()
if not re.fullmatch(r'[a-zA-Z0-9._-]+', args.tag):
    parser.error("Invalid release tag")
catalog = json.loads(args.output.read_text()) if args.only else {}
for name in args.only or components:
    path, = args.directory.glob(f'Flowcy-{name}-*.zip')
    version = path.stem.split('-')[-1]
    if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', version) or path.name != f'Flowcy-{name}-{version}.zip':
        raise ValueError(f'Invalid archive name: {path.name}')
    with ZipFile(path) as archive:
        if archive.testzip() is not None:
            raise ValueError(f'Corrupt archive: {path.name}')
        files = {}
        seen = set()
        for entry in archive.infolist():
            if (entry.filename.startswith('/') or '..' in entry.filename.split('/')
                    or entry.external_attr >> 28 == 10 or entry.filename in seen):
                raise ValueError(f'Invalid archive entry: {entry.filename}')
            seen.add(entry.filename)
            if entry.is_dir():
                continue
            if name in ('player', 'mlx'):
                files[entry.filename] = hashlib.sha256(archive.read(entry)).hexdigest()
        if name in ('player', 'mlx') and not files:
            raise ValueError(f'Empty native archive: {path.name}')
        catalog[name] = dict(tag=args.tag, version=version, bytes=path.stat().st_size,
                             sha256=hashlib.sha256(path.read_bytes()).hexdigest(), files=files)
if set(catalog) != set(components):
    raise ValueError('Incomplete component catalog')
args.output.write_text(json.dumps(catalog, indent=2, sort_keys=True)+'\n')
