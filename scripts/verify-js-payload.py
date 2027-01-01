#!/usr/bin/env python3
"""Checks the JavaScript a built app, or a Linux install, actually carries.

The lockfile under default-agent/, channels/ and adapters/ must be the one committed in this
checkout. The packages installed beside it must be exactly its production packages, by
place, name and version: none missing but what the build removes on purpose, and none that
only development or an optional install brings, which the audit does not read. Nothing may carry a package manager
or a vendor's CLI build: an installed machine installs no packages, and the harness CLIs
are the person's own. What is installed is thus what release-check.py audits.

Usage: verify-js-payload.py <Resources> [--list]
"""
import argparse
import importlib.util
import json
from pathlib import Path
import re

SCRIPTS = Path(__file__).resolve().parent
SOURCE = SCRIPTS.parent
PROJECTS = ('default-agent', 'channels', 'adapters')
PACKAGE_MANAGERS = {'npm', 'pnpm', 'yarn', 'corepack', 'npx', 'pacote', 'node-gyp', '@npmcli/arborist'}
PLATFORM = r'(darwin|linux|win32)-(x64|arm64)(-musl)?'
VENDOR_CLI = re.compile(rf'@anthropic-ai/claude-code(-{PLATFORM})?|@anthropic-ai/claude-agent-sdk-{PLATFORM}|@openai/codex-{PLATFORM}')
NATIVE = {bytes.fromhex(magic) for magic in ('feedface', 'cefaedfe', 'feedfacf', 'cffaedfe', 'cafebabe', 'bebafeca', 'cafebabf', 'bfbafeca', '7f454c46')}


def prune_rules():
    spec = importlib.util.spec_from_file_location('prune', SCRIPTS / 'prune-channels-sdk.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def installed(project):
    """Each package folder under the project's node_modules, by its lockfile key."""
    found = {}
    def read(modules, prefix):
        if not modules.is_dir():
            return
        for entry in sorted(modules.iterdir()):
            if entry.name.startswith('.'):
                continue
            folders = sorted(entry.iterdir()) if entry.name.startswith('@') else [entry]
            for folder in folders:
                key = f'{prefix}node_modules/{folder.relative_to(modules).as_posix()}'
                found[key] = folder
                read(folder / 'node_modules', key + '/')
    read(project / 'node_modules', '')
    return found


def expected(name, lock):
    """The lockfile keys the build ships for a project."""
    keys = {key for key, entry in lock['packages'].items()
            if key and not entry.get('dev') and not entry.get('optional') and not entry.get('devOptional')}
    if name == 'channels':
        # prune-channels-sdk.py: the SDK is Pi Durable's.
        keys &= prune_rules().kept(lock)
    if name == 'default-agent':
        # prepare-default-agent.sh removes Chord's unused plugin compiler.
        keys = {key for key in keys if not re.search(r'node_modules/(esbuild|@esbuild/[^/]+)$', key)}
    return keys


def name_of(key, entry):
    """The name its manifest must have: an alias's own, which the lockfile records, or its folder's."""
    return entry.get('name') or key.rsplit('node_modules/', 1)[1]


def check(resources, source=SOURCE):
    problems, packages = [], []
    for name in PROJECTS:
        project = resources / name
        # What is installed is held to the audited lockfile, never to what the payload says of itself.
        lock = json.loads((source / name / 'package-lock.json').read_text())
        for record in ('package.json', 'package-lock.json'):
            staged = project / record
            if not staged.is_file():
                problems.append(f'{name}: no {record}')
            elif staged.read_bytes() != (source / name / record).read_bytes():
                problems.append(f'{name}: {record} is not the committed one')
        found, ships = installed(project), expected(name, lock)
        for key, folder in found.items():
            try:
                manifest = json.loads((folder / 'package.json').read_text())
                package, version = manifest['name'], manifest['version']
            except (OSError, KeyError, ValueError):
                problems.append(f'{name}: {key} has no readable package.json')
                continue
            packages.append((name, key, package, version))
            entry = lock['packages'].get(key)
            if entry is None:
                problems.append(f'{name}: {key} is not in its lockfile')
                continue
            if key not in ships:
                problems.append(f'{name}: {key} is in its lockfile but does not ship')
            if package != name_of(key, entry):
                problems.append(f'{name}: {key} is {package}; its lockfile has {name_of(key, entry)}')
            if entry.get('version') != version:
                problems.append(f'{name}: {key} is {version}; its lockfile has {entry.get("version")}')
        for key in sorted(ships - set(found)):
            problems.append(f'{name}: {key} is missing')
    for path in sorted(resources.rglob('*')):
        place = path.relative_to(resources).as_posix()
        if path.parent.name == 'node_modules' or path.parent.parent.name == 'node_modules':
            package = place.rsplit('node_modules/', 1)[1]
            if package in PACKAGE_MANAGERS:
                problems.append(f'{place}: a package manager')
            if VENDOR_CLI.fullmatch(package):
                problems.append(f"{place}: a vendor's CLI build")
        # The build before this one shipped npm outside any node_modules folder.
        if path.name in ('npm-cli.js', 'npx-cli.js') or place in ('default-agent/lib', 'node'):
            problems.append(f'{place}: a package manager')
        if place.startswith(('channels/', 'adapters/')) and path.is_file() and not path.is_symlink():
            with path.open('rb') as source:
                if source.read(4) in NATIVE:
                    problems.append(f'{place}: native code')
    return problems, packages


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('resources', type=Path)
    parser.add_argument('--list', action='store_true', help='print every package that ships')
    args = parser.parse_args()
    problems, packages = check(args.resources)
    if args.list:
        for project, key, package, version in packages:
            print(f'{project}\t{package}\t{version}\t{key}')
    if problems:
        raise SystemExit('The JavaScript payload differs from what is audited:\n' + '\n'.join(f'- {line}' for line in problems))
    print(f'{len(packages)} packages in {args.resources} match their lockfiles. No package manager or vendor CLI ships.')


if __name__ == '__main__':
    main()
