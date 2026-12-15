#!/usr/bin/env python3
"""Writes website/downloads/<platform>.json: what the site's /download/ page and guides offer for that platform.

scripts/write-downloads.py <platform> <version> <tag|-> <file>... [--date YYYY-MM-DD]
The packaging scripts call it last. Each file needs its <file>.sha256 (shasum output) beside it; the size comes
from the file. The tag is the GitHub release the files are on ("-" for macOS, whose files the site serves).
scripts/write-downloads.py --self-test checks it on two made-up files.
"""
from datetime import datetime, timezone
from pathlib import Path
import json
import re
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent
KINDS = {'-setup.exe': 'setup', '.dmg': 'dmg', '.zip': 'zip', '.deb': 'deb', '.AppImage': 'appimage'}
PRIMARY = {'dmg', 'setup', 'deb', 'appimage'}  # the main download; the rest are other formats of the same build


def describe(path, platform, tag):
    name = path.name
    arch = re.search(r'-(x64|arm64|universal)[-.]', name)
    kind = next((kind for suffix, kind in KINDS.items() if name.endswith(suffix)), None)
    if not arch or not kind:
        raise SystemExit(f'{name}: no arch (-x64, -arm64, -universal) or no known kind ({", ".join(KINDS)})')
    sha256 = Path(f'{path}.sha256').read_text().split()[0]
    if not re.fullmatch(r'[0-9a-f]{64}', sha256):
        raise SystemExit(f'{path}.sha256: not a SHA-256')
    file = {'arch': arch.group(1), 'kind': kind}
    if kind in PRIMARY:
        file['primary'] = True
    url = f'/releases/{name}' if platform == 'macos' else f'https://github.com/devjasha/Zurafa/releases/download/{tag}/{name}'
    file.update(url=url, size=path.stat().st_size, sha256=sha256)
    return file


def release(platform, version, tag, paths, released):
    if platform != 'macos' and tag == '-':
        raise SystemExit(f'{platform}: needs the GitHub release tag its files are on')
    data = {'version': version, 'channel': 'stable' if platform == 'macos' else 'preview'}
    preview = re.search(r'-preview\.(\d+)$', tag)
    if preview:
        data['preview'] = int(preview.group(1))
    if tag != '-':
        data['tag'] = tag
    data['released'] = released
    data['notes'] = f'/docs/changelog/#{version.replace(".", "-")}' if platform == 'macos' else f'https://github.com/devjasha/Zurafa/releases/tag/{tag}'
    data['files'] = sorted((describe(Path(p), platform, tag) for p in paths), key=lambda f: f['url'].rsplit('/', 1)[-1])
    return data


def self_test():
    with tempfile.TemporaryDirectory() as folder:
        for name, body in (('Zurafa-1.2.3-windows-arm64-setup.exe', b'abc'), ('Zurafa-1.2.3-windows-arm64.zip', b'zipzip')):
            (Path(folder) / name).write_bytes(body)
            (Path(folder) / f'{name}.sha256').write_text(f'{"ab" * 32}  build/{name}\n')  # shasum run from the repo root
        data = release('windows', '1.2.3', 'v1.2.3-windows-preview.7', [f'{folder}/Zurafa-1.2.3-windows-arm64.zip', f'{folder}/Zurafa-1.2.3-windows-arm64-setup.exe'], '2026-12-14')
    assert (data['version'], data['channel'], data['preview'], data['released']) == ('1.2.3', 'preview', 7, '2026-12-14'), data
    assert data['notes'] == 'https://github.com/devjasha/Zurafa/releases/tag/v1.2.3-windows-preview.7', data
    setup, archive = data['files']
    assert setup == {'arch': 'arm64', 'kind': 'setup', 'primary': True, 'size': 3, 'sha256': 'ab' * 32,
                     'url': 'https://github.com/devjasha/Zurafa/releases/download/v1.2.3-windows-preview.7/Zurafa-1.2.3-windows-arm64-setup.exe'}, setup
    assert archive['kind'] == 'zip' and 'primary' not in archive and archive['size'] == 6, archive
    print('write-downloads.py: self-test passed')


def main(args):
    if args == ['--self-test']:
        return self_test()
    released = datetime.now(timezone.utc).date().isoformat()
    if len(args) > 1 and args[-2] == '--date':
        released, args = args[-1], args[:-2]
    if len(args) < 4:
        raise SystemExit(__doc__)
    platform, version, tag, *paths = args
    out = ROOT / 'website' / 'downloads' / f'{platform}.json'
    out.write_text(json.dumps(release(platform, version, tag, paths, released), indent=1) + '\n', encoding='utf-8')
    print(f'Wrote {out.relative_to(ROOT)}')


if __name__ == '__main__':
    main(sys.argv[1:])
