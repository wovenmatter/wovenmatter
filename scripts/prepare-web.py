#!/usr/bin/env python3
"""Stage the offline UI, sharing the native artwork and App state runtime."""
import re
import shutil
import sys
import textwrap
from pathlib import Path

root = Path(__file__).resolve().parents[1]
app = root / "app/App"
out = Path(sys.argv[1])
# Only replace a folder produced by this script. Never remove a caller's files.
if out.exists() and any(out.iterdir()):
    if out.resolve() == (root / "web").resolve() or not (out / "artifact-state.js").is_file():
        sys.exit("Choose an empty output directory for the web UI.")
    shutil.rmtree(out)
out.mkdir(parents=True, exist_ok=True)
assets = {}
for path in (root / "web").iterdir():
    if path.suffix in (".js", ".css", ".html", ".svg"):
        assets[path.name] = path
for path in sorted((app / "SharedAssets.xcassets").glob("*/*.imageset/*.svg")):
    name = re.sub(r"-s\d+\.svg$", ".svg", path.name)
    assets.setdefault(name, path)
for name in ("Inter.ttf", "FONT_LICENSES.txt"):
    assets[name] = app / "Fonts" / name

source = (app / "Documents/ArtifactStateJavaScript.swift").read_text()
match = re.search(r'let bootstrap = #"""\n(.*?)\n    """#', source, re.S)
if not match:
    sys.exit("Cannot read the shared App state bootstrap.")
(out / "artifact-state.js").write_text(textwrap.dedent(match[1]) + "\n")
for name, path in assets.items():
    shutil.copyfile(path, out / name)
