#!/usr/bin/env python3
"""Exact release asset inventory and provenance, written by the feed phase and
verified again before upload and publication."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import xml.etree.ElementTree as ET

SPARKLE = '{http://www.andymatuschak.org/xml-namespaces/sparkle}'
PUBLIC_KEY = 'fuIqCE9IUmecB8Hjj44IcBz2XrVX/fMxenjhsTJIglI='
def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()

def inventory(folder):
    return sorted(p.name for p in folder.iterdir() if p.is_file() and p.name != 'SHA256SUMS.txt')

def delta_name(version, build):
    return re.compile(r'WovenMatter_' + re.escape(version) + '_' + str(build) + r'_from_([1-9][0-9]*)_arm64\.delta')

def prepare(folder, version, build, revision):
    asset = f'WovenMatter_{version}_{build}_arm64.dmg'
    deltas = sorted(p.name for p in folder.glob('*.delta'))
    assembly = sorted(p.name for p in folder.glob('*.pack')) + (['assembly.json'] if (folder / 'assembly.json').exists() else [])
    record = dict(version=version, build=build, source_revision=revision,
                  full_asset=asset, delta_assets=deltas, assembly_assets=assembly, public_ed_key=PUBLIC_KEY)
    (folder / 'release-build.json').write_text(json.dumps(record, indent=2) + '\n')
    (folder / 'SHA256SUMS.txt').write_text(''.join(f'{digest(folder / name)}  {name}\n' for name in inventory(folder)))
    verify(folder, version, revision)

def verify(folder, version, revision):
    record = json.loads((folder / 'release-build.json').read_text())
    build = record['build']
    assert isinstance(build, int) and not isinstance(build, bool) and build > 0
    asset = f'WovenMatter_{version}_{build}_arm64.dmg'
    deltas = record.get('delta_assets')
    assert isinstance(deltas, list) and len(deltas) <= 1, 'At most one delta per release'
    bases = {}
    for name in deltas:
        match = isinstance(name, str) and delta_name(version, build).fullmatch(name)
        assert match and int(match[1]) < build, f'Invalid delta asset: {name}'
        bases[name] = match[1]
    # The assembled update is its pack and signed index, or nothing.
    assembly = record.get('assembly_assets')
    pack = f'WovenMatter_{version}_{build}_arm64.pack'
    assert assembly in ([], [pack, 'assembly.json']), 'Invalid assembled update assets'
    assert record == dict(version=version, build=build, source_revision=revision,
                          full_asset=asset, delta_assets=deltas, assembly_assets=assembly,
                          public_ed_key=PUBLIC_KEY), 'Unexpected release record'
    assert re.fullmatch('[0-9a-f]{40}', revision)
    # The feed's archive carries the build; the download badge links the plain name.
    download = f'WovenMatter_{version}_arm64.dmg'
    # Only the recorded delta may join the full update; any other file fails.
    expected = sorted([asset, download, 'appcast.xml', 'release-build.json', *deltas, *assembly])
    assert inventory(folder) == expected, 'Unexpected release asset inventory'
    checksums = {}
    for line in (folder / 'SHA256SUMS.txt').read_text().splitlines():
        match = re.fullmatch(r'([0-9a-f]{64})  ([A-Za-z0-9_.-]+)', line)
        assert match and match[2] not in checksums, 'Invalid checksum inventory'
        checksums[match[2]] = match[1]
    assert sorted(checksums) == expected, 'Incomplete checksum inventory'
    for name, sha in checksums.items():
        assert digest(folder / name) == sha, f'Checksum mismatch: {name}'
    assert checksums[asset] == checksums[download], 'Download DMG differs from signed update'
    prefix = f'https://github.com/wovenmatter/wovenmatter/releases/download/v{version}/'
    items = ET.parse(folder / 'appcast.xml').findall('./channel/item')
    assert len(items) == 1, 'Feed must contain exactly the current build'
    item = items[0]
    assert item.findtext(SPARKLE + 'version') == str(build)
    assert item.findtext(SPARKLE + 'shortVersionString') == version
    full = item.findall('enclosure')
    assert len(full) == 1 and full[0].attrib['url'] == prefix + asset
    offered = item.findall(SPARKLE + 'deltas/enclosure')
    assert sorted(e.attrib['url'] for e in offered) == [prefix + name for name in deltas], 'Feed deltas differ from the release record'
    for enclosure in full + offered:
        name = enclosure.attrib['url'].removeprefix(prefix)
        assert int(enclosure.attrib['length']) == (folder / name).stat().st_size
        assert enclosure.attrib.get(SPARKLE + 'edSignature'), 'Unsigned update enclosure'
        if name in bases:
            assert enclosure.attrib.get(SPARKLE + 'deltaFrom') == bases[name], f'Delta base differs from its name: {name}'
    if assembly:
        # The index's first line is its signature (verify-update-signatures.swift).
        index = json.loads((folder / 'assembly.json').read_text().split('\n', 1)[1])
        assert (index['version'], index['build'], index['pack'], index['full']) == (
            version, build, prefix + pack, int(full[0].attrib['length'])), 'Assembled update differs from the release'
    print(f'Verified update inventory: v{version} build {build} at {revision}' + (f', with delta from build {next(iter(bases.values()))}' if bases else ', full-only')
          + (', and an assembled update.' if assembly else '.'))
    return record

if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('mode', choices=['prepare', 'verify'])
    parser.add_argument('folder', type=Path)
    parser.add_argument('version')
    parser.add_argument('revision')
    parser.add_argument('--build', type=int)
    args = parser.parse_args()
    if not re.fullmatch(r'\d+\.\d+\.\d+', args.version):
        parser.error('Invalid version')
    if args.mode == 'prepare':
        prepare(args.folder, args.version, args.build, args.revision)
    else:
        verify(args.folder, args.version, args.revision)
