#!/usr/bin/env python3
"""Validate generated pages, navigation links, and the docs search index."""

from html.parser import HTMLParser
from pathlib import Path
import json
import re
from urllib.parse import urlsplit, unquote

from build import DOWNLOADS, PAGES, ROOT

DIST = ROOT / "dist"


class Links(HTMLParser):
    def __init__(self):
        super().__init__()
        self.links = []
        self.ids = set()

    def handle_starttag(self, tag, attrs):
        values = dict(attrs)
        if values.get('id'):
            self.ids.add(values['id'])
        for name in ('href', 'src'):
            if values.get(name):
                self.links.append(values[name])


def target(path):
    relative = unquote(path).lstrip('/')
    candidate = DIST / relative
    return candidate / 'index.html' if path.endswith('/') else candidate


def feed(path):
    """version and file URLs of an electron-updater feed."""
    text = path.read_text(encoding='utf-8')
    return re.search(r'^version: (\S+)', text, re.M).group(1), re.findall(r'^  - url: (\S+)', text, re.M)


def check_downloads():
    """downloads/*.json: well-formed, its site files present, and in step with the update feeds."""
    errors = []
    for platform, release in DOWNLOADS.items():
        for file in release.get('files', []):
            if not re.fullmatch(r'[0-9a-f]{64}', file['sha256']) or not file['size'] > 0:
                errors.append(f'downloads/{platform}.json: bad sha256 or size for {file["url"]}')
            if file['url'].startswith('/'):
                local = DIST / file['url'].lstrip('/')
                # CI checks out without dist/releases and touches 0-byte stand-ins: only a real file has a size to compare.
                if not local.is_file():
                    errors.append(f'downloads/{platform}.json: {file["url"]} is not in dist')
                elif local.stat().st_size and local.stat().st_size != file['size']:
                    errors.append(f'downloads/{platform}.json: {file["url"]} is {local.stat().st_size} bytes, not {file["size"]}')
    if 'macos' in DOWNLOADS:
        appcast = re.search(r'<sparkle:shortVersionString>([^<]+)<', (DIST / 'appcast.xml').read_text(encoding='utf-8')).group(1)
        if appcast != DOWNLOADS['macos']['version']:
            errors.append(f'downloads/macos.json: version {DOWNLOADS["macos"]["version"]}, appcast.xml {appcast}')
    feeds = {'windows': {'x64': 'windows/x64/latest.yml', 'arm64': 'windows/arm64/latest.yml'},
             'linux': {'x64': 'linux/x64/latest-linux.yml', 'arm64': 'linux/arm64/latest-linux-arm64.yml'}}
    for platform, paths in feeds.items():
        if platform not in DOWNLOADS:
            continue
        release = DOWNLOADS[platform]
        for arch, path in paths.items():
            version, urls = feed(DIST / path)
            if version != release['version']:
                errors.append(f'{path}: version {version}, downloads/{platform}.json {release["version"]}')
            if platform == 'windows':
                setup = next(f['url'] for f in release['files'] if f['arch'] == arch and f['kind'] == 'setup')
                if not urls or urls[0].rsplit('/', 1)[-1] != setup.rsplit('/', 1)[-1]:
                    errors.append(f'{path}: installer {urls[:1]}, downloads/windows.json {setup}')
            # The Linux feed names the AppImage and the .deb: electron-updater picks one by the installed package type.
            elif set(urls) != {f['url'] for f in release['files'] if f['arch'] == arch and f['kind'] in ('appimage', 'deb')}:
                errors.append(f'{path}: files {urls} differ from downloads/linux.json')
    return errors


def main():
    pages = list(DIST.rglob('*.html'))
    expected = 2 + len(PAGES) + (ROOT / 'download.html').exists()
    assert len(pages) == expected, f'expected homepage, 404, download page and {len(PAGES)} guides ({expected} pages), found {len(pages)}'
    errors = check_downloads()
    for page in pages:
        source = page.read_text(encoding='utf-8')
        if '{{' in source or '<!--if' in source:  # also every {{platform.key}} download token
            errors.append(f'{page}: unrendered template token or platform block')
        for block in re.findall(r'<script type="application/ld\+json">(.*?)</script>', source, re.S):
            try:
                json.loads(block)
            except ValueError as error:
                errors.append(f'{page}: structured data does not parse: {error}')
        parsed = Links()
        parsed.feed(source)
        if 'main' not in parsed.ids:
            errors.append(f'{page}: missing main landmark')
        for link in parsed.links:
            url = urlsplit(link)
            if url.scheme or url.netloc:
                continue
            destination = page if not url.path else target(url.path) if url.path.startswith('/') else (page.parent / url.path)
            if not destination.is_file():
                errors.append(f'{page}: broken link {link}')
            elif url.fragment:
                other = Links()
                other.feed(destination.read_text(encoding='utf-8'))
                if url.fragment not in other.ids:
                    errors.append(f'{page}: missing anchor {link}')
    search = json.loads((DIST / 'assets/search.json').read_text(encoding='utf-8'))
    if len(search) != len(PAGES):
        errors.append('search index does not contain all guides')
    if errors:
        raise SystemExit('\n'.join(errors))
    print(f'Validated {len(pages)} pages, internal links, anchors, and docs search index')


if __name__ == '__main__':
    main()
