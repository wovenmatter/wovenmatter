#!/usr/bin/env python3
"""Daily dependency and release security report for a desktop release, run on a maintainer Mac
(never on GitHub).

Lists every top-level package the Mac app ships or builds with that is behind
its upstream stable release: the direct npm dependencies of each project, the
directly declared Swift packages, and the runtime records (Node, npm, CEF,
Sparkle, Cua Driver, Docker Engine, the bot images' Ubuntu, Node and
Playwright, the Mac VM guest, the Swift toolchain and SQLite the Linux server
is built with, Lucide, and the exact-pinned GitHub Actions). Packages are
taken as upstream ships them, so what they pin themselves is not listed.
Also lists known vulnerabilities in what ships (npm audit of production
dependencies, OSV for resolved Swift packages, newer Node security releases), and
copies of one selection that disagree. iPhone-only packages (`ios/`) are out
of scope. Changes nothing; prints a Markdown report.
--security-only skips ordinary upstream version checks. Exit 1 for findings,
2 for incomplete checks, 0 otherwise. Review findings before publication.
"""
import argparse
import json
from pathlib import Path
import re
import subprocess
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
LOCKFILES = ['default-agent', 'bots', 'harnesses/npm-runtime']
SWIFT_GRAPHS = ['app/Package.resolved', 'server/Package.resolved', 'library/Package.resolved']
SWIFT_MANIFESTS = ['server/Package.swift', 'library/Package.swift']
PINNED_ACTIONS = ['.github/workflows/release.yml', '.github/workflows/pr-author.yml']

def get(url, payload=None):
    data = None if payload is None else json.dumps(payload).encode()
    request = urllib.request.Request(url, data=data, headers={'User-Agent': 'release-check',
                                                              'Content-Type': 'application/json'})
    with urllib.request.urlopen(request, timeout=60) as response:
        return response.read()

def fetch(url, payload=None):
    return json.loads(get(url, payload))

def text(url):
    return get(url).decode()

def record(path):
    return json.loads((ROOT / path).read_text())

def npm(folder, *args):
    result = subprocess.run(['npm', *args, '--package-lock-only', '--json'], cwd=ROOT / folder,
                            capture_output=True, text=True, timeout=120)
    # Both commands also return 1 for a successful lookup with findings.
    try:
        data = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise ValueError(f'invalid npm {args[0]} output in {folder}') from error
    if result.returncode not in (0, 1) or not isinstance(data, dict) or 'error' in data:
        raise ValueError(f'npm {args[0]} failed in {folder}')
    if args[0] == 'audit':
        total = data.get('metadata', {}).get('vulnerabilities', {}).get('total')
        data = data.get('vulnerabilities')
        if not isinstance(data, dict) or type(total) is not int or total != len(data):
            raise ValueError(f'inconsistent npm audit totals in {folder}')
        for item in data.values():
            via = item.get('via')
            if (item.get('severity') not in ('info', 'low', 'moderate', 'high', 'critical')
                    or not isinstance(via, list) or not via):
                raise ValueError(f'incomplete npm advisory in {folder}')
    if not isinstance(data, dict) or (result.returncode and not data):
        raise ValueError(f'incomplete npm {args[0]} response in {folder}')
    return data

def numeric(version):
    return tuple(int(part) for part in re.findall(r'\d+', version)[:3])

def every_number(version):
    return tuple(int(part) for part in re.findall(r'\d+', version))

def tags(url, pattern):
    """Stable tags of a Git repository whose whole name matches `pattern`, by its first group."""
    output = subprocess.run(['git', 'ls-remote', '--tags', '--refs', url], capture_output=True, text=True, check=True, timeout=90).stdout
    versions = [m[1] for t in output.split() if (m := re.fullmatch('refs/tags/' + pattern, t))]
    if not versions:
        raise ValueError(f'no matching releases for {url}')
    return versions

def npm_section(outdated, vulnerable):
    for folder in LOCKFILES:
        lock = json.loads((ROOT / folder / 'package-lock.json').read_text())['packages']
        for name, info in sorted(npm(folder, 'outdated').items()):
            current = lock.get(f'node_modules/{name}', {}).get('version')
            latest = info['latest']
            if not current or not numeric(latest):
                raise ValueError(f'missing npm version for {name} in {folder}')
            if numeric(current) < numeric(latest):
                outdated.append(f'npm `{name}` in `{folder}`: {current} → {latest}')

def npm_security(outdated, vulnerable):
    failures = []
    for folder in LOCKFILES:
        try:
            findings = npm(folder, 'audit', '--omit=dev')
        except (OSError, subprocess.SubprocessError, ValueError) as error:
            failures.append(f'{folder}: {error}')
            continue
        for name, item in sorted(findings.items()):
            titles = sorted({f"{v['title']} ({v['url']})" for v in item.get('via', []) if isinstance(v, dict)})
            fix = item.get('fixAvailable')
            remedy = 'fix available' if fix else 'no fix published'
            if isinstance(fix, dict) and fix.get('isSemVerMajor'):
                remedy = f'npm suggests {fix["name"]} {fix["version"]} (breaking change)'
            vulnerable.append(f'**{item["severity"]}** npm `{name}` in `{folder}` (production graph): '
                              f'{"; ".join(titles) or "via " + ", ".join(map(str, item.get("via", [])))} — {remedy}')

    if failures:
        raise ValueError('; '.join(failures))

def swift_pins(*, include_transitive=False):
    direct = {url.removesuffix('.git').lower() for manifest in SWIFT_MANIFESTS
              for url in re.findall(r'\.package\(url: "([^"]+)"', (ROOT / manifest).read_text())}
    pins = {}
    sparkle = record('app/Updater/sparkle-version.json')
    workspace = 'app/WovenMatter.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved'
    if record(workspace) != record('app/Package.resolved'):
        raise ValueError('Xcode and app Swift graphs disagree')
    for graph in SWIFT_GRAPHS:
        resolved = record(graph)['pins']
        if not resolved:
            raise ValueError(f'empty Swift graph in {graph}')
        for pin in resolved:
            url = pin['location'].removesuffix('.git').lower()
            state = pin['state']
            if pin['identity'] == 'sparkle':
                if state['revision'] != sparkle['revision']:
                    raise ValueError('Sparkle revision mismatch')
                version = sparkle['version']
            else:
                version = state['version']
            if not version:
                raise ValueError(f'missing Swift version in {graph}')
            if include_transitive or url in direct:
                pins.setdefault((pin['identity'], version), (url, []))[1].append(graph)
    if not direct or not direct.issubset({url for url, _ in pins.values()}):
        raise ValueError('missing direct Swift package pins')
    if include_transitive and ('sparkle', sparkle['version']) not in pins:
        raise ValueError('missing Sparkle pin')
    return sorted(pins.items())

def swift_section(outdated, vulnerable):
    for (identity, version), (url, graphs) in swift_pins():
        stable = tags(url, r'v?(\d+\.\d+\.\d+)')
        latest = max(stable, key=numeric)
        if numeric(version) < numeric(latest):
            outdated.append(f'Swift `{identity}` in {", ".join(f"`{g}`" for g in graphs)}: {version} → {latest}')

def swift_security(outdated, vulnerable):
    queries = []
    for (identity, version), (url, _) in swift_pins(include_transitive=True):
        # OSV silently returns {} for a full clone URL. SwiftURL uses host/owner/repo.
        name = url.removeprefix('https://')
        if not re.fullmatch(r'github[.]com/[^/]+/[^/]+', name):
            raise ValueError(f'unrecognized Swift package URL: {url}')
        queries.append((identity, {'package': {'ecosystem': 'SwiftURL', 'name': name}, 'version': version}))
    if queries:
        results = fetch('https://api.osv.dev/v1/querybatch', {'queries': [q for _, q in queries]})['results']
        if not isinstance(results, list) or len(results) != len(queries):
            raise ValueError('incomplete OSV response')
        for (name, query), result in zip(queries, results):
            if (not isinstance(result, dict) or set(result) - {'vulns', 'next_page_token'}
                    or result.get('next_page_token') or not isinstance(result.get('vulns', []), list)):
                raise ValueError(f'incomplete OSV response for {name}')
            for vuln in result.get('vulns', []):
                if not isinstance(vuln.get('id'), str) or not vuln['id'].strip():
                    raise ValueError(f'missing OSV advisory ID for {name}')
                vulnerable.append(f'Swift `{name}` {query["version"]}: {vuln["id"]} (see https://osv.dev/vulnerability/{vuln["id"]})')

def node_section(outdated, vulnerable):
    node = (ROOT / 'default-agent/.node-version').read_text().strip()
    releases = [r for r in fetch('https://nodejs.org/dist/index.json')
                if re.fullmatch(r'v\d+\.\d+\.\d+', r['version'])]
    if not any(r['version'] == 'v' + node for r in releases):
        raise ValueError(f'Node index missing pinned release {node}')
    if any(type(r.get('security')) is not bool for r in releases
           if numeric(r['version'])[0] == numeric(node)[0] and numeric(r['version']) >= numeric(node)):
        raise ValueError('missing Node security flag')
    latest = max((r['version'].lstrip('v') for r in releases), key=numeric)
    if numeric(node) < numeric(latest):
        outdated.append(f'Node (Mac app and Linux server): {node} → {latest}')
    security = [r['version'].lstrip('v') for r in releases
                if numeric(r['version']) > numeric(node)
                and numeric(r['version'])[0] == numeric(node)[0] and r['security']]
    if security:
        vulnerable.append(f'**security** Node {node} (ships): newer security releases {", ".join(security)}')

def npm_runtime_section(outdated, vulnerable):
    npm_record = record('harnesses/npm-version.json')['version']
    newest = fetch('https://registry.npmjs.org/npm/latest')['version']
    if numeric(npm_record) < numeric(newest):
        outdated.append(f'npm (bundled tooling, `harnesses/npm-version.json`): {npm_record} → {newest}')

def mac_section(outdated, vulnerable):
    cef = record('app/Browser/cef-version.json')
    builds = fetch('https://cef-builds.spotifycdn.com/index.json')['macosarm64']['versions']
    # The index lists builds by publication time, and CEF patches older branches after newer ones.
    stable = max((v['cef_version'] for v in builds if v['channel'] == 'stable'), key=numeric)
    if numeric(cef['version']) < numeric(stable):
        outdated.append(f'CEF/Chromium (bundled): {cef["version"]} → {stable} (review security fixes)')

def desktop_section(outdated, vulnerable):
    sparkle = record('app/Updater/sparkle-version.json')['version']
    newest = fetch('https://api.github.com/repos/sparkle-project/Sparkle/releases/latest')['tag_name']
    if numeric(sparkle) < numeric(newest):
        outdated.append(f'Sparkle (bundled): {sparkle} → {newest}')
    cua = record('app/Automation/cua-version.json')['version']
    # A published release with the universal executable, not a bare tag: tags appear before their assets.
    stable = [m[1] for r in fetch('https://api.github.com/repos/trycua/cua/releases?per_page=100')
              if not r['draft'] and (m := re.fullmatch(r'cua-driver-rs-v(\d+\.\d+\.\d+)', r['tag_name']))
              and any(a['name'] == f'cua-driver-rs-{m[1]}-darwin-universal-binary.tar.gz' for a in r['assets'])]
    newest = max(stable, key=numeric)
    if numeric(cua) < numeric(newest):
        outdated.append(f'Cua Driver (bundled): {cua} → {newest}')

def vm_guest_section(outdated, vulnerable):
    guest = record('app/VMHelper/guest-version.json')
    image = guest['image']
    suite_url = image['url'].rsplit('/release-', 1)[0] + '/'
    serials = re.findall(r'href="release-(\d{8})/"', text(suite_url))
    if max(serials) > image['serial']:
        outdated.append(f'VM guest Ubuntu cloud image: {image["serial"]} → {max(serials)}')
    docker = guest['docker']
    packages = text(f'{docker["repository"]}/dists/{docker["suite"]}/stable/binary-arm64/Packages')
    for package, key in (('docker-ce', 'dockerCE'), ('containerd.io', 'containerd')):
        versions = re.findall(rf'^Package: {re.escape(package)}\n(?:[^\n]+\n)*?Version: (\S+)', packages, re.M)
        newest = max(versions, key=every_number)
        if every_number(docker[key]) < every_number(newest):
            outdated.append(f'VM guest `{package}`: {docker[key]} → {newest}')

def linux_server_section(outdated, vulnerable):
    build = record('server/linux-build.json')
    swift = build['swiftVersion']
    releases = tags('https://github.com/swiftlang/swift.git', r'swift-(\d+\.\d+(?:\.\d+)?)-RELEASE')
    newest = max(releases, key=numeric)
    if numeric(swift) < numeric(newest):
        outdated.append(f'Swift toolchain and Static Linux SDK (Linux server): {swift} → {newest}')
    current = re.search(r'sqlite-amalgamation-(\d+)\.zip', build['sqliteURL'])[1]
    published = re.findall(r'sqlite-amalgamation-(\d+)\.zip', text('https://www.sqlite.org/download.html'))
    if int(max(published)) > int(current):
        outdated.append(f'SQLite (Linux server): {current} → {max(published)}')

def latest_release(repo):
    """Newest stable release tag of a GitHub repository and the commit it names."""
    found = {}
    for line in subprocess.run(['git', 'ls-remote', '--tags', f'https://github.com/{repo}.git'],
                               capture_output=True, text=True, check=True, timeout=90).stdout.splitlines():
        sha, ref = line.split('\t')
        name = ref.removeprefix('refs/tags/')
        if name.endswith('^{}'):
            found[name[:-3]] = sha
        else:
            found.setdefault(name, sha)
    stable = [t for t in found if re.fullmatch(r'v\d+\.\d+\.\d+', t)]
    newest = max(stable, key=numeric)
    return newest, found[newest]

def records_section(outdated, vulnerable):
    engine = (ROOT / 'bots/engine/bots-engine.py').read_text()
    docker = re.search(r"DOCKER_VERSION = '([^']+)'", engine)[1]
    published = re.findall(r'docker-(\d+\.\d+\.\d+)\.tgz', text('https://download.docker.com/linux/static/stable/x86_64/'))
    newest = max(published, key=numeric)
    if numeric(docker) < numeric(newest):
        outdated.append(f'Docker Engine (Linux bot engines, `bots/engine/bots-engine.py`): {docker} → {newest}')
    guest = record('app/VMHelper/guest-version.json')['docker']['dockerCE']
    if not guest.split(':')[-1].startswith(docker + '-'):
        outdated.append(f'Mac VM `docker-ce` {guest} does not match the Docker Engine release {docker}')

    images = {path: (ROOT / path).read_text() for path in ('bots/image/Dockerfile', 'bots/image/toolchain/Dockerfile')}
    ubuntu = {re.search(r'^FROM ubuntu:(\S+)', body, re.M)[1] for body in images.values()}
    releases = re.findall(r'^Version: (\d+\.\d+)', text('https://changelogs.ubuntu.com/meta-release'), re.M)
    newest = max(releases, key=numeric)
    for current in sorted(ubuntu):
        if numeric(current) < numeric(newest):
            outdated.append(f'Ubuntu (bot images): {current} → {newest}')
    toolchain = images['bots/image/toolchain/Dockerfile']
    node = (ROOT / 'default-agent/.node-version').read_text().strip()
    image_node = re.search(r'ARG NODE_VERSION=(\S+)', toolchain)[1]
    if image_node != node:
        outdated.append(f'Node (bot toolchain image): {image_node} → {node} (`default-agent/.node-version`)')
    playwright = record('default-agent/package-lock.json')['packages']['node_modules/playwright-core']['version']
    image_playwright = re.search(r'ARG PLAYWRIGHT_VERSION=(\S+)', toolchain)[1]
    if image_playwright != playwright:
        outdated.append(f'Playwright (bot toolchain image): {image_playwright} → {playwright} (`default-agent` lockfile)')

    newest = fetch('https://registry.npmjs.org/playwright/latest')['version']
    if numeric(image_playwright) < numeric(newest):
        outdated.append(f'Playwright (bot toolchain image): {image_playwright} → {newest}')

    lucide = record('docs/assets/lucide-provenance.json')['version']
    newest = fetch('https://registry.npmjs.org/lucide-static/latest')['version']
    if numeric(lucide) < numeric(newest):
        outdated.append(f'Lucide icons (`docs/assets/lucide-provenance.json`): {lucide} → {newest}')

    for workflow in PINNED_ACTIONS:
        actions = re.findall(r'uses: ([\w-]+/[\w-]+)@([0-9a-f]{40})\b', (ROOT / workflow).read_text())
        if not actions:
            raise ValueError(f'no pinned actions found in {workflow}')
        for repo, sha in actions:
            newest, commit = latest_release(repo)
            if commit != sha:
                outdated.append(f'GitHub Action `{repo}` in `{workflow}`: {sha[:12]} → {newest}')

    swift = record('server/linux-build.json')['swiftVersion']
    container = re.search(r'container: swift:(\S+?)-', (ROOT / '.github/workflows/ci.yml').read_text())[1]
    if container != swift:
        outdated.append(f'PR CI Swift container {container} does not match the Linux server toolchain {swift}')

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--security-only', action='store_true')
    args = parser.parse_args()
    outdated, vulnerable, failures = [], [], []
    sections = [npm_security, swift_security, node_section]
    if not args.security_only:
        sections.extend([mac_section, npm_section, swift_section, npm_runtime_section, desktop_section,
                         vm_guest_section, linux_server_section, records_section])
    for section in sections:
        try:
            section(outdated, vulnerable)
        except Exception as error:
            failures.append(f'{section.__name__}: {error}')
    try:
        revision = subprocess.check_output(['git', 'rev-parse', '--short', 'HEAD'], cwd=ROOT, text=True).strip()
    except (OSError, subprocess.CalledProcessError) as error:
        failures.append(f'git revision: {error}')
        revision = 'unknown'
    print(f'# Release dependency check ({revision})')
    for heading, entries in [('Runtime updates' if args.security_only else 'Outdated', outdated),
                             ('Security findings', vulnerable), ('Incomplete checks', failures)]:
        print(f'\n## {heading} ({len(entries)})\n')
        print('\n'.join(f'- {line}' for line in entries) or
              ('Incomplete.' if failures and entries is not failures else 'None reported.'))
    return 2 if failures else 1 if vulnerable else 0

if __name__ == '__main__':
    raise SystemExit(main())
