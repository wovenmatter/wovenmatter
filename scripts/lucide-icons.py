#!/usr/bin/env python3
"""Writes the apps' Lucide icons from one lucide-static release.

The icons are those `LucideGlyph` names in `app/App/Views/WovenStyle.swift`, at
their stroke widths, and every channel icon in
`app/App/Views/ChannelIcons.swift`, at 1.5. For each it writes a template
imageset in `app/App/SharedAssets.xcassets/Lucide`, removes the Lucide
imagesets nothing names, fills in each channel icon's search words from
Lucide's tags, copies the release's license to
`docs/assets/LUCIDE_LICENSE.txt` (which both apps bundle), and records the
release, the license and every asset's digest in
`docs/assets/lucide-provenance.json`.

    scripts/lucide-icons.py               # the recorded release
    scripts/lucide-icons.py --version X   # another release, for maintenance

An asset that already has the release's drawing at its stroke is left as it is. The
release's tarball is checked against the registry's integrity, and against the
recorded one when it is the recorded release. Exit 1 when a name is not a
Lucide icon of that release.
"""
import argparse
import base64
import hashlib
import io
import json
import pathlib
import re
import shutil
import sys
import tarfile
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
CATALOG = ROOT / 'app/App/SharedAssets.xcassets/Lucide'
GLYPHS = ROOT / 'app/App/Views/WovenStyle.swift'
CHANNEL_ICONS = ROOT / 'app/App/Views/ChannelIcons.swift'
PROVENANCE = ROOT / 'docs/assets/lucide-provenance.json'
STROKES = {'s15': '1.5', 's175': '1.75', 's20': '2', 's25': '2.5'}
CHANNEL_STROKE = 's15'
# One channel icon: `.init("rocket", "release boost …"),`
CHANNEL_ENTRY = re.compile(r'\.init\("([a-z0-9-]+)", "[^"]*"\)')


def fetch(url):
    request = urllib.request.Request(url, headers={'User-Agent': 'lucide-icons'})
    with urllib.request.urlopen(request, timeout=60) as response:
        return response.read()


def release(version, recorded):
    """The release's files by path inside its package."""
    meta = json.loads(fetch(f'https://registry.npmjs.org/lucide-static/{version}'))
    integrity = meta['dist']['integrity']
    if version == recorded['version'] and integrity != recorded['integrity']:
        raise SystemExit(f'The registry\'s integrity for lucide-static {version} is not the recorded one.')
    tarball = fetch(meta['dist']['tarball'])
    algorithm, digest = integrity.split('-', 1)
    if base64.b64encode(hashlib.new(algorithm, tarball).digest()).decode() != digest:
        raise SystemExit(f'lucide-static {version} does not match its integrity.')
    files = {}
    with tarfile.open(fileobj=io.BytesIO(tarball), mode='r:gz') as archive:
        for member in archive.getmembers():
            if member.isfile() and member.name.startswith('package/'):
                files[member.name.removeprefix('package/')] = archive.extractfile(member).read()
    return meta['dist']['tarball'], integrity, files


def glyph_assets():
    """`lucide-<name>-<stroke>` for each `LucideGlyph` drawn from Lucide."""
    found = []
    for name, stroke in re.findall(r'Self\("([a-z0-9-]+)"(?:, stroke: "(s\d+)")?\)', GLYPHS.read_text()):
        found.append((name, stroke or 's15'))
    return found


def channel_names():
    names = CHANNEL_ENTRY.findall(CHANNEL_ICONS.read_text())
    duplicates = sorted({name for name in names if names.count(name) > 1})
    if duplicates:
        raise SystemExit(f'Channel icons listed twice: {", ".join(duplicates)}')
    return names


def template(source, stroke):
    """Lucide's drawing with black template strokes at `stroke`, without its classes."""
    drawing = re.search(r'<svg[^>]*>\n(.*)</svg>', source, re.S)
    if not drawing:
        raise ValueError('not a Lucide icon')
    return ('<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" '
            'stroke="#000000" stroke-linecap="round" stroke-linejoin="round"\n'
            f'  stroke-width="{STROKES[stroke]}">\n' + drawing.group(1) + '</svg>\n')


def drawn(svg):
    """What an asset draws, however its tags are laid out: its stroke width and its shapes."""
    return re.search(r'stroke-width="([^"]*)"', svg).group(1), re.search(r'<svg[^>]*>\n(.*)</svg>', svg, re.S).group(1)


def imageset_contents(asset):
    return json.dumps({
        'images': [{'filename': f'{asset}.svg', 'idiom': 'universal'}],
        'info': {'author': 'xcode', 'version': 1},
        'properties': {'template-rendering-intent': 'template'},
    }, indent=2) + '\n'


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--version', help='the lucide-static release; the recorded one when omitted')
    args = parser.parse_args()

    recorded = json.loads(PROVENANCE.read_text())
    version = args.version or recorded['version']
    tarball, integrity, files = release(version, recorded)
    tags = json.loads(files['tags.json'])

    names = channel_names()
    wanted = dict.fromkeys(glyph_assets() + [(name, CHANNEL_STROKE) for name in names])
    missing = [name for name, _ in wanted if f'icons/{name}.svg' not in files]
    untagged = [name for name in names if name not in tags]
    if missing or untagged:
        if missing:
            print(f'Not Lucide icons in {version}: {", ".join(sorted(set(missing)))}', file=sys.stderr)
        if untagged:
            print(f'Aliases, not Lucide\'s own names, in {version}: {", ".join(untagged)}', file=sys.stderr)
        return 1

    assets = {}
    for name, stroke in wanted:
        asset = f'lucide-{name}-{stroke}'
        path = f'app/App/SharedAssets.xcassets/Lucide/{asset}.imageset/{asset}.svg'
        folder = CATALOG / f'{asset}.imageset'
        svg = template(files[f'icons/{name}.svg'].decode(), stroke)
        current = (ROOT / path).read_text() if (ROOT / path).is_file() else None
        if current and drawn(current) == drawn(svg):
            svg = current
        else:
            folder.mkdir(parents=True, exist_ok=True)
            (folder / f'{asset}.svg').write_text(svg)
            (folder / 'Contents.json').write_text(imageset_contents(asset))
        assets[path] = {'upstream': f'{name}.svg', 'sha256': hashlib.sha256(svg.encode()).hexdigest()}

    kept_folders = {pathlib.Path(path).parent.name for path in assets}
    for folder in CATALOG.glob('lucide-*.imageset'):
        if folder.name not in kept_folders:
            shutil.rmtree(folder)

    def words(match):
        text = ' '.join(tags[match.group(1)]).replace('\\', ' ').replace('"', ' ')
        return f'.init("{match.group(1)}", "{text}")'
    CHANNEL_ICONS.write_text(CHANNEL_ENTRY.sub(words, CHANNEL_ICONS.read_text()))

    license = files['LICENSE']
    (ROOT / recorded['license']['path']).write_bytes(license)
    recorded['license']['sha256'] = hashlib.sha256(license).hexdigest()
    recorded.update({
        'version': version,
        'tarball': tarball,
        'integrity': integrity,
        'source': f'https://github.com/lucide-icons/lucide/tree/{version}',
        'assets': dict(sorted(assets.items())),
    })
    PROVENANCE.write_text(json.dumps(recorded, indent=2) + '\n')
    print(f'{len(assets)} Lucide icons from lucide-static {version}, {len(names)} of them for channels.')
    return 0


if __name__ == '__main__':
    sys.exit(main())
