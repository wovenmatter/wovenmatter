"""Stage only the recorded headless shells, including their licenses."""
import json
import pathlib
import shutil
import subprocess
import sys

scripts = pathlib.Path(__file__).resolve().parent
output = pathlib.Path(sys.argv[1])
record = json.loads((output / 'browser-build.json').read_text())
browsers = json.loads((output / 'node_modules/playwright-core/browsers.json').read_text())['browsers']
version = next(b['browserVersion'] for b in browsers if b['name'] == 'chromium-headless-shell')
if version != record['version']:
    sys.exit('Refresh browser-build.json alongside Playwright.')
for platform, folder in [('mac-' + sys.argv[2], 'bin/browser'), ('linux64', 'browser-x86_64'),
                         ('linux-arm64', 'browser-aarch64')]:
    name = 'chrome-headless-shell-' + platform
    url = f'https://cdn.playwright.dev/builds/cft/{version}/{platform}/{name}.zip'
    archive = subprocess.check_output([sys.executable, str(scripts / 'cached-download.py'),
                                       url, 'sha256', record['sha256'][platform]], text=True).strip()
    destination = output / folder
    if destination.exists():
        shutil.rmtree(destination)
    subprocess.run(['/usr/bin/unzip', '-q', archive, '-d', str(output)], check=True)
    (output / name).rename(destination)
