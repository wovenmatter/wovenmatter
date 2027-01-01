#!/usr/bin/env bash
set -euo pipefail

app="${1:?usage: validate-native-app.sh /path/to/Woven Matter.app}"
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
info_plist="${app}/Contents/Info.plist"
test -f "$info_plist"
executable_name="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$info_plist")"
main_executable="${app}/Contents/MacOS/${executable_name}"
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info_plist")"
test -x "$main_executable"
case "$bundle_id" in
  wovenmatter.desktop|wovenmatter.desktop.dev|wovenmatter.desktop.dev.*) ;;
  *) printf 'Unexpected bundle identifier: %s\n' "$bundle_id" >&2; exit 1 ;;
esac
test "$(/usr/libexec/PlistBuddy -c 'Print :LSMultipleInstancesProhibited' "$info_plist")" = true
# The app's own program is this Mac's background server (app/App/ServerEntry.swift).
# grep reads all input (no -q): an early exit would SIGPIPE nm under pipefail.
# Xcode links the server into the debug dylib for development instances.
server_code="$main_executable"
if [[ "$bundle_id" == wovenmatter.desktop.dev.* && -f "$main_executable.debug.dylib" ]]; then
  server_code="$main_executable.debug.dylib"
fi
nm -j "$server_code" | grep WovenServerKit >/dev/null

frameworks="$app/Contents/Frameworks"
cef="$frameworks/Chromium Embedded Framework.framework"
test -f "$cef/Resources/Info.plist"
test -x "$cef/Chromium Embedded Framework"
codesign --verify --strict "$cef"
for suffix in '' ' (GPU)' ' (Renderer)' ' (Plugin)' ' (Alerts)'; do
  helper="$frameworks/$executable_name Helper$suffix.app"
  test -x "$helper/Contents/MacOS/$executable_name Helper$suffix"
  codesign --verify --strict "$helper"
done
test -f "$app/Contents/Resources/BrowserLicenses/LICENSE.txt"
test -f "$app/Contents/Resources/BrowserLicenses/CREDITS.html"
resources="${app}/Contents/Resources"
cmp "$repo_root/docs/assets/LUCIDE_LICENSE.txt" "$resources/LUCIDE_LICENSE.txt"
for font in "$repo_root"/app/App/Fonts/*; do cmp "$font" "$resources/$(basename "$font")"; done
test -x "${resources}/Cua/cua-driver"
test -f "${resources}/Cua/LICENSE.txt"
test -f "${resources}/Cua/THIRD-PARTY-NOTICES.md"
python3 - "${resources}/Cua" <<'PY'
import hashlib, json, pathlib, subprocess, sys
root = pathlib.Path(sys.argv[1])
record = json.loads((root / 'cua-version.json').read_text())
assert hashlib.sha256((root / 'cua-driver').read_bytes()).hexdigest() == record['binarySHA256']
subprocess.run(['codesign', '--verify', '--strict', str(root / 'cua-driver')], check=True)
PY
python3 "$(cd "$(dirname "$0")" && pwd)/validate-cua.py" "${resources}/Cua/cua-driver"
test -x "${resources}/default-agent/bin/node"
test -x "${resources}/default-agent/bin/browser/chrome-headless-shell"
test -s "${resources}/default-agent/bin/browser/LICENSE.headless_shell"
# A Linux machine downloads its own Chromium at install.
test ! -e "${resources}/default-agent/browser-x86_64"
test ! -e "${resources}/default-agent/browser-aarch64"
codesign --verify --strict "${resources}/default-agent/bin/browser/chrome-headless-shell"
test -f "${resources}/default-agent/src/background-browser.mjs"
test -f "${resources}/default-agent/src/main.mjs"
test -f "${resources}/default-agent/node_modules/@earendil-works/pi-coding-agent/package.json"
test -f "${resources}/default-agent/node_modules/@earendil-works/pi-durable/package.json"
pi_dependency_root() {
  "${resources}/default-agent/bin/node" --input-type=module --eval \
    'import { createRequire } from "node:module"; import { dirname } from "node:path";
     const require = createRequire(process.argv[1]);
     console.log(dirname(require.resolve(process.argv[2] + "/package.json")));' \
    "${resources}/default-agent/node_modules/@earendil-works/pi-coding-agent/package.json" "$1"
}
tui_root="$(pi_dependency_root @earendil-works/pi-tui)"
chord_root="$(pi_dependency_root @earendil-works/chord)"
test -f "$tui_root/dist/index.js"
test ! -e "$tui_root/native"
test -f "$chord_root/package.json"
for modules in "${resources}/default-agent/node_modules" "${resources}/default-agent/node_modules/@earendil-works/pi-coding-agent/node_modules" "${resources}/default-agent/node_modules/@earendil-works/pi-durable/node_modules"; do
  test ! -e "$modules/esbuild"
  test ! -e "$modules/@esbuild"
  test ! -e "$modules/.bin/esbuild"
  test ! -L "$modules/.bin/esbuild"
done
# Import the actual trimmed agent and its SDKs, not just package manifests. Importing
# starts nothing: no account checks, model discovery, credentials or provider requests.
"${resources}/default-agent/bin/node" --input-type=module --eval \
  'import { pathToFileURL } from "node:url"; await import(pathToFileURL(process.argv[1]));' \
  "${resources}/default-agent/src/agent.mjs"
test -f "${resources}/default-agent/node_modules/@anthropic-ai/claude-agent-sdk/package.json"
# No Claude engine anywhere: Pi Durable and the channels run the installed Claude Code.
engines="$(find "$resources" -path '*/@anthropic-ai/claude-agent-sdk-*-*' -prune -print)"
test -z "$engines" || { printf 'Claude engine packages in the app:\n%s\n' "$engines" >&2; exit 1; }
# The channels runtime (Resources/channels): its sources and production dependencies only. It
# loads the default agent's SDK copy above (prepare-channels.sh), so it carries no copy of its own.
channels="${resources}/channels"
for file in package.json package-lock.json src/cli.ts helper/github-cli.mjs helper/bin/ssh; do
  test -f "$channels/$file"
done
test ! -e "$channels/test"
test ! -e "$channels/node_modules/vitest"
test ! -e "$channels/node_modules/typescript"
test -f "$channels/node_modules/zod/package.json"
test ! -e "$channels/node_modules/@anthropic-ai"
test ! -e "$channels/node_modules/@earendil-works"
# The bundled Node runs the channels CLI (the runtime has no version of its own).
"${resources}/default-agent/bin/node" "$channels/src/cli.ts" --help | grep '^Usage: ' >/dev/null
# The ACP adapters (Resources/adapters), run by the same Node. They start without a CLI
# build of their own; adapters/test covers how each answers.
"${resources}/default-agent/bin/node" --input-type=module --eval \
  'import { readFileSync } from "node:fs"; import { join } from "node:path";
   const [resources] = process.argv.slice(1);
   const { harnesses } = JSON.parse(readFileSync(join(resources, "harnesses/catalog.json"), "utf8"));
   const adapted = harnesses.filter(harness => harness.adapterPackage);
   if (adapted.length !== 2) throw new Error("The catalog names " + adapted.length + " adapters.");
   for (const { adapterPackage, command } of adapted) {
     const folder = join(resources, "adapters/node_modules", adapterPackage);
     readFileSync(join(folder, JSON.parse(readFileSync(join(folder, "package.json"), "utf8")).bin[command]));
   }' "$resources"
# Every JavaScript package is one the audited lockfiles record, and no package manager or vendor CLI ships.
python3 -B "$repo_root/scripts/verify-js-payload.py" "$resources"
# The harness files are this checkout's and nothing an earlier build left.
diff -r -x .DS_Store "$repo_root/harnesses" "${resources}/harnesses"
# Only those three ship as Node packages. A runtime folder an earlier build made under
# another name stays in an incrementally built app, and would ship stale code.
packages="$(find "$resources" -mindepth 2 -maxdepth 2 -name package.json \
  -not -path "${resources}/default-agent/*" -not -path "${channels}/*" -not -path "${resources}/adapters/*")"
test -z "$packages" || { printf 'Node packages outside the two runtimes and the adapters:\n%s\n' "$packages" >&2; exit 1; }
test -f "${resources}/harnesses/catalog.json"
test -x "${resources}/harnesses/codex-app-server.sh"
test -f "${resources}/harnesses/codex-app-server.mjs"
test -f "${resources}/harnesses/woven-mcp.mjs"
test -f "${resources}/default-agent/.node-version"

# The Linux server this Mac installs over SSH (scripts/prepare-linux-server.sh): a
# static woven-server for each architecture LinuxInstall accepts, and the Linux Node
# the target downloads, as server/linux-build.json records it. Nothing else.
python3 -I - "${resources}/linux-server" "${resources}/default-agent/.node-version" "$repo_root/server/linux-build.json" <<'PY'
import json, os, pathlib, sys
root = pathlib.Path(sys.argv[1])
record = json.loads(pathlib.Path(sys.argv[3]).read_text())
expected = {'version': pathlib.Path(sys.argv[2]).read_text().strip(),
            'x86_64': record['nodeLinuxX64SHA256'], 'aarch64': record['nodeLinuxArm64SHA256']}
assert json.loads((root / 'node.json').read_text()) == expected, 'linux-server/node.json does not match the recorded Linux Node'
assert sorted(p.relative_to(root).as_posix() for p in root.rglob('*')) == \
    ['linux-aarch64', 'linux-aarch64/woven-server', 'linux-x86_64', 'linux-x86_64/woven-server', 'node.json'], \
    'linux-server holds more than the two servers and node.json'
for arch, machine in (('x86_64', 0x3E), ('aarch64', 0xB7)):
    server = root / f'linux-{arch}' / 'woven-server'
    assert server.is_file() and not server.is_symlink() and os.access(server, os.X_OK), \
        f'linux-{arch}/woven-server is not an executable file'
    with server.open('rb') as executable:
        header = executable.read(20)
    assert header[:4] == b'\x7fELF' and int.from_bytes(header[18:20], 'little') == machine, \
        f'linux-{arch}/woven-server is not a Linux {arch} executable'
PY

printf '%s\n' 'Native app validation passed.'
