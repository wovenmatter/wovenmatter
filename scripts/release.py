#!/usr/bin/env python3
"""Plan and publish a desktop release from a clean checkout of main."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

REPO = 'wovenmatter/wovenmatter'
ROOT = Path(__file__).resolve().parents[1]
PLACEHOLDER = 'Signed and notarized Apple Silicon release.'


def require(condition, message):
    if not condition:
        sys.exit(message)


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def run(*args):
    subprocess.run(args, check=True, pass_fds=(int(os.environ['WOVEN_RELEASE_FD']),))


def version(tag):
    require(re.fullmatch(r'v0\.(0|[1-9][0-9]*)\.[0-9]', tag), f'Unsupported release version: {tag}')
    return tuple(map(int, tag[1:].split('.')))


def successor(tag):
    _, minor, patch = version(tag)
    return f'v0.{minor + (patch == 9)}.{(patch + 1) % 10}'


def refs():
    tags = {}
    peeled = {}
    for line in output('git', 'ls-remote', '--tags', 'origin', 'refs/tags/v*').splitlines():
        sha, ref = line.split()
        name = ref[len('refs/tags/'):]
        if name.endswith('^{}'):
            peeled[name[:-3]] = sha
        else:
            tags[name] = sha
    return {**tags, **peeled}


def inspect_state(sha, draft_id=None):
    """Allow main to advance after planning, never change the chosen source."""
    require(output('git', 'rev-parse', 'HEAD') == sha and not output('git', 'status', '--porcelain'),
            'Use a clean, dedicated checkout of the planned revision')
    output('git', 'fetch', '--no-tags', 'origin', 'main')
    output('git', 'merge-base', '--is-ancestor', sha, 'origin/main')
    api = f'repos/{REPO}/releases'
    latest = json.loads(output('gh', 'api', api + '/latest'))
    base = latest['tag_name']
    tag = successor(base)
    pages = json.loads(output('gh', 'api', '--paginate', '--slurp', api + '?per_page=100'))
    releases = [item for page in pages for item in page]
    drafts = [item for item in releases if item['draft'] and item['tag_name'] == tag]
    public = [item for item in releases if not item['draft'] and not item['prerelease']]
    require([item['id'] for item in public if item['tag_name'] == base] == [latest['id']]
            and all(item['published_at'] <= latest['published_at'] for item in public),
            'Inconsistent latest public release')
    tags = refs()
    require(all(version(name) <= version(base) for name in tags
                if name != tag and re.fullmatch(r'v[0-9]+\.[0-9]+\.[0-9]+', name)),
            'Later release tag conflicts with latest public release')
    require(base in tags, 'Missing remote tag for latest public release')
    previous = tags[base]
    output('git', 'merge-base', '--is-ancestor', previous, sha)
    require(all(commit != sha or name in (base, tag) for name, commit in tags.items()),
            'Another release tag already points at this revision')
    require(not any(item['tag_name'] == tag and not item['draft'] for item in releases),
            'Next release already exists')
    if draft_id is None:
        require(not drafts and tag not in tags and not output('git', 'tag', '--list', tag),
                'Conflicting draft or tag. Investigate before proceeding')
    else:
        require(len(drafts) == 1 and drafts[0]['id'] == draft_id
                and drafts[0]['target_commitish'] == sha and not drafts[0]['prerelease']
                and drafts[0]['body'] == PLACEHOLDER and tags.get(tag) == sha,
                'Release draft or tag changed')
    return base, previous, latest['id'], tag, sha


def security():
    checker = Path('scripts/release-check.py')
    # Older checkers ignore unknown arguments and perform freshness checks.
    require('--security-only' in checker.read_text(), 'Missing security-only checker prerequisite')
    for attempt in range(2):
        result = subprocess.run([sys.executable, str(checker), '--security-only'],
                                stdout=subprocess.PIPE, text=True)
        print(result.stdout, flush=True)
        if result.returncode in (0, 1):
            require(result.stdout.strip(), 'Missing security report')
            return result.returncode, result.stdout
        if result.returncode != 2 or attempt:
            sys.exit('Security assessment incomplete. Hold release')
        time.sleep(30)


def validate_notes(body, base, tag):
    url = f'https://github.com/{REPO}'
    badge = ('[![Download Woven Matter for Apple silicon](https://img.shields.io/badge/'
             'Download-Woven_Matter_for_Apple_silicon-000000?logo=apple&logoColor=white)]'
             f'({url}/releases/download/{tag}/WovenMatter_{tag[1:]}_arm64.dmg)')
    parts = body.strip().split('\n\n')
    require(parts[0] == badge and parts[-3:] == [
        f'[Full changelog]({url}/compare/{base}...{tag})', '## How to update',
        'Go to Settings > Updates to check for and install the update.'], 'Incorrect badge or release footer')
    middle = parts[1:-3]
    for title in ('## New features', '## Improvements and fixes'):
        if middle and middle[0] == title:
            require(len(middle) >= 2 and all(re.fullmatch(r'- \S.*', line)
                                            for line in middle[1].split('\n')), 'Expected feature or fix bullets')
            middle = middle[2:]
    require(not middle, 'Unexpected description section or introduction')


def wait_for_signing(tag, sha):
    for _ in range(240):
        runs = json.loads(output('gh', 'run', 'list', '--repo', REPO, '--workflow', 'release.yml',
                                 '--event', 'push', '--branch', tag, '--json', 'headSha,status,conclusion'))
        # A retry can reuse a failed tag after the underlying fix lands.
        runs = [r for r in runs if r['headSha'] == sha or r['status'] != 'completed'
                or r['conclusion'] != 'failure']
        if runs:
            require(len(runs) == 1 and runs[0]['headSha'] == sha, 'Conflicting signing run')
            if runs[0]['status'] == 'completed':
                require(runs[0]['conclusion'] == 'success', 'Signing failed')
                return
        time.sleep(30)
    sys.exit('Signing timed out. Inspect the private draft')


def execute(state, body):
    base, _, _, tag, sha = state
    validate_notes(body, base, tag)
    with tempfile.TemporaryDirectory() as directory:
        notes = Path(directory) / 'notes.md'
        notes.write_text(body, encoding='utf-8')
        os.environ.update(WOVEN_RELEASE_WORK=directory + '/build', WOVEN_RELEASE_SHA=sha)
        source = Path(directory) / 'build/source'
        try:
            run('scripts/cut-release.sh', 'build', tag[1:])
            require(inspect_state(sha) == state, 'Release baseline changed during build')
            run('scripts/cut-release.sh', 'ship', tag[1:])
        finally:
            if (source / '.git').is_file():
                output('git', 'worktree', 'remove', '--force', str(source))
        draft_id = int((Path(directory) / 'build/draft-id').read_text())
        wait_for_signing(tag, sha)
        digest = hashlib.sha256(body.encode()).hexdigest()
        os.environ['WOVEN_RELEASE_STATE'] = json.dumps([state, draft_id, digest])
        run('scripts/publish-release.sh', '--verify-only', tag, sha)
        run('scripts/publish-release.sh', '--notes', str(notes), tag, sha)
        require(refs().get(tag) == sha, 'Public tag no longer matches verified source')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['plan', 'execute', 'guard'])
    parser.add_argument('--plan')
    parser.add_argument('--tag')
    parser.add_argument('--sha')
    parser.add_argument('--notes', type=Path)
    parser.add_argument('--triaged-nonblocking', action='store_true')
    args = parser.parse_args()
    os.chdir(ROOT)
    os.environ.update(PYTHONDONTWRITEBYTECODE='1', GH_HOST='github.com', GH_REPO=REPO,
                      GH_PROMPT_DISABLED='1', GH_BROWSER='/usr/bin/false')
    if args.action == 'guard':
        state, draft_id, digest = json.loads(os.environ['WOVEN_RELEASE_STATE'])
        require([args.tag, args.sha] == state[-2:], 'Unexpected release tag or source')
        if args.notes:
            require(hashlib.sha256(args.notes.read_bytes()).hexdigest() == digest, 'Release notes changed')
            validate_notes(args.notes.read_text(encoding='utf-8'), state[0], args.tag)
        require(list(inspect_state(state[-1], draft_id)) == state, 'Release baseline changed')
        return
    if args.action == 'execute':
        require(args.notes and args.plan, 'Notes and plan required')
    run('scripts/check-release-access.sh')
    sha = output('git', 'rev-parse', 'HEAD')
    state = inspect_state(sha)
    base, previous, _, tag, sha = state
    if args.action == 'plan':
        require(sha == output('git', 'rev-parse', 'origin/main'), 'Plan from current origin/main')
    if previous == sha:
        print('No main advance since the latest public release')
        return
    print(f'{base}..{tag}: {previous}..{sha}', flush=True)
    status, report = security()
    token = hashlib.sha256(json.dumps([state, status, report]).encode()).hexdigest()
    if args.action == 'plan':
        print(f'Plan: {token}')
        if status:
            print('Hold for findings triage')
        return
    require(args.plan == token, 'Source, baseline or security report changed. Replan')
    require(not status or args.triaged_nonblocking, 'Unresolved security findings')
    execute(state, args.notes.read_text(encoding='utf-8'))


if __name__ == '__main__':
    if 'WOVEN_RELEASE_FD' not in os.environ:
        os.execv(sys.executable, [sys.executable, str(ROOT / 'scripts/release-lock.py'), sys.executable,
                                  str(Path(__file__).resolve()), *sys.argv[1:]])
    main()
