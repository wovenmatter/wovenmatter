# Third-party notices

Woven Matter includes, adapts, or installs the third-party software and assets
below. Each keeps its own license. Where a component ships its own license and
notice files (for example inside bundled `node_modules`, `Resources/BrowserLicenses`,
or a container image), those files are retained unchanged. The app's own copy
of these attributions is `app/App/ThirdPartyNotices.txt`.

## Harnesses

Woven Matter works with these third-party coding agents. It does not bundle
them: Settings installs each one from its official source, or Woven Matter uses
the installation you already have. Each remains under its own license and terms.

- [Codex](https://github.com/openai/codex), from OpenAI, through the
  [Codex ACP adapter](https://github.com/agentclientprotocol/codex-acp)
- [Claude Code](https://code.claude.com), from Anthropic, through the
  [Claude Agent ACP adapter](https://github.com/agentclientprotocol/claude-agent-acp)
- [Grok Build](https://docs.x.ai/build/cli/reference), from xAI
- [OpenCode](https://opencode.ai)

Their names and marks belong to their owners; see the harness identity marks
below and [TRADEMARKS.md](TRADEMARKS.md).

## Pi and Pi Durable

Pi Durable, Woven Matter's built-in agent, is built on
[Pi](https://github.com/earendil-works/pi) from Earendil Works. It bundles
[`@earendil-works/pi-durable`](https://github.com/earendil-works/pi/tree/main/packages/durable)
for native execution and persistence. Its
[upstream license](https://github.com/earendil-works/pi/blob/main/LICENSE)
is MIT, with `Copyright (c) 2025 Mario Zechner`.

The Mac and Linux runtime (`default-agent/`) also bundles `@earendil-works/pi-ai`,
`@earendil-works/chord`, and `@earendil-works/pi-coding-agent` from the same
project and license, and `typebox` (MIT). The iPhone app (beta) bundles Pi
Durable, Pi AI, Pi Schema, Chord, Pi Telemetry, and `partial-json` into one
script, with their licenses in its `THIRD_PARTY_LICENSES.txt`.

Native store ownership uses `proper-lockfile` from
[Made With MOXY](https://github.com/moxystudio/node-proper-lockfile).
It is MIT licensed, with
`Copyright (c) 2018 Made With MOXY Lda <hello@moxy.studio>`.
The MIT permission and disclaimer terms reproduced above apply to these packages.
Bundled dependencies retain their own upstream licenses and notices.

Pi Durable can use Claude models through the
[Claude Agent SDK](https://github.com/anthropics/claude-agent-sdk-typescript),
which is © Anthropic PBC and used under
[Anthropic's terms](https://code.claude.com/docs/en/legal-and-compliance). It
runs the Claude Code installed on each machine; no copy of Claude Code ships.

## Lucide

The apps' Lucide icon assets are derived from `lucide-static`. The selected
release, published tarball integrity, and per-asset hashes are recorded in
`docs/assets/lucide-provenance.json`.

Copyright (c) 2022 Lucide Contributors
Copyright (c) 2026 Lucide Icons and Contributors

The complete upstream license, including Feather-derived icons and their MIT
notice, is preserved in [LUCIDE_LICENSE.txt](docs/assets/LUCIDE_LICENSE.txt) and
both apps’ bundled `LUCIDE_LICENSE.txt`.

Permission to use, copy, modify, and/or distribute this software for any
purpose with or without fee is hereby granted, provided that the above
copyright notice and this permission notice appear in all copies.

THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY
SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN ACTION
OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF OR IN
CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.

## Fonts

Notes offer Inter, Geist, Instrument Serif and Cal Sans, which the app bundles
from [Google Fonts](https://github.com/google/fonts) unchanged. Each is
licensed under the SIL Open Font License 1.1. The source commit and per-file
hashes are recorded in `docs/assets/font-provenance.json`; the copyright
notices and the full license are in `app/App/Fonts/FONT_LICENSES.txt`, bundled
as `FONT_LICENSES.txt`.

- [Inter](https://github.com/rsms/inter): Copyright 2020 The Inter Project Authors
- [Geist](https://github.com/vercel/geist-font): Copyright 2024 The Geist Project Authors
- [Instrument Serif](https://github.com/Instrument/instrument-serif): Copyright 2022 The Instrument Serif Project Authors
- [Cal Sans](https://github.com/calcom/sans): Copyright 2021 The Cal Sans Project Authors

General Sans and Satoshi are offered only where the Mac already has them
installed; their license does not allow an app to include them.

## Inspiration

Woven Matter takes inspiration from [T3 Code](https://github.com/pingdotgg/t3code)
and [Codex Bar](https://github.com/steipete/codexbar), among other projects,
for usage tracking, provider account limits, and how assistant text streams in.
The private request cards and their one-use reference and file delivery
modes adapt [T3 Code’s secret requests](https://github.com/pingdotgg/t3code/tree/b4f39ce8dec177a912f37fe27881faa0f3134d47/apps/server/src/secrets)
to Woven Matter’s Swift client and server.

Both projects are licensed under the MIT License. T3 Code carries copyright
`Copyright (c) 2026 T3 Tools Inc.` Codex Bar carries copyright
`Copyright (c) 2025 Peter Steinberger`. The MIT terms printed below apply.

## Harness identity marks

The app displays third-party marks only to identify the harness used by an
agent. The marks remain trademarks of their respective owners and are not
Woven Matter branding.

| Asset | Source | Terms and modifications |
|---|---|---|
| Codex | [Lobe Icons `Codex`](https://github.com/lobehub/lobe-icons/tree/master/src/Codex) | MIT-licensed color SVG retained at `docs/assets/harness-logos/codex.svg`; the app uses that path with its white tile removed, its numbers written out with separators (AppKit misreads compact arc flags) and its view box cropped to the cloud |
| OpenAI | [T3 Code `openai_dark.svg`](https://github.com/pingdotgg/t3code/blob/afa83098064e7dca524a1e42dea3de03a883a0b6/apps/marketing/public/harnesses/openai_dark.svg) | T3 Code is MIT licensed; white fill changed to a template-compatible black fill and offered as the alternate Codex harness mark |
| Claude | [Anthropic press kit](https://www.anthropic.com/press-kit) | Official `Claude Spark - Clay.svg`; unmodified |
| Grok | [xAI brand guidelines](https://x.ai/legal/brand-guidelines) | Official `Grok_Logomark_Dark.svg`; unmodified and used referentially as required by xAI |
| Pi | [Pi press kit](https://pi.dev/press-kit), [primary color SVG](https://pi.dev/logo-auto.svg) | Official color pixel mark from the MIT-licensed Pi project retained at `docs/assets/harness-logos/pi-color.svg`; the app places it on the same circular black badge as the black-and-white variant, preserving matching canvas dimensions, padding, and mark bounds, and uses it by default for Pi Durable. The existing circular black-and-white badge remains an alternate Pi Durable icon |
| OpenCode | [OpenCode brand guidelines](https://opencode.ai/brand) | Official pixel logomark reconstructed from the published brand “O”; two-tone fills retained |

An open-source repository license does not transfer ownership of the underlying
brand marks. The Codex-specific terminal mark above is retained with its
community-source provenance and must be used only to identify the Codex harness.

The MIT-licensed sources above carry these copyright notices:

- Copyright (c) 2023 LobeHub
- Copyright (c) 2026 T3 Tools Inc.
- Copyright (c) 2025 Mario Zechner

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

## Chromium Embedded Framework

The built-in browser bundles the
[Chromium Embedded Framework](https://github.com/chromiumembedded/cef) (CEF)
release recorded in `app/Browser/cef-version.json`, with its checksummed upstream binary
distribution. CEF is licensed under the BSD 3-Clause License, copyright
Marshall A. Greenblatt with portions copyright Google Inc. Chromium and its
components are licensed under the BSD 3-Clause License and the licenses listed
in Chromium's credits. CEF's `LICENSE.txt` and Chromium's `CREDITS.html` ship
unchanged in the app under `Resources/BrowserLicenses`.

## Browser and computer automation

Woven Matter bundles [Cua Driver](https://github.com/trycua/cua) under MIT, copyright 2025 Cua AI, Inc., as recorded in
`app/Automation/cua-version.json`. The upstream signed universal executable is
retained unchanged.
Its license and third-party notices are included in `app/Automation` and shipped
under `Resources/Cua` in the app. No Cua Spaces or perception/model extension is bundled.

Browser automation bundles `playwright-core` from
[Microsoft Playwright](https://github.com/microsoft/playwright) under Apache-2.0
and `ws` from [websockets/ws](https://github.com/websockets/ws) under MIT.
Their upstream licenses remain in the bundled Node dependencies. Playwright
connects to CEF for native tabs. Background browsing uses the Chrome Headless
Shell distributions recorded in `default-agent/browser-build.json`. Each
distribution includes the upstream `LICENSE.headless_shell` beside its executable.

Pi Durable and the bots runtime bundle `@modelcontextprotocol/sdk` from
[the MCP TypeScript SDK](https://github.com/modelcontextprotocol/typescript-sdk)
as a dependency of their Pi packages. Their complete upstream licenses and notices remain in the
bundled Node dependencies.

## Bots runtime

The bots runtime (`bots/`, shipped under `Resources/bots`) is ported from Woven Matter's Pi Bot server. It bundles the locked
production dependencies in `bots/package-lock.json`, installed unmodified with
`npm ci --omit=dev`: `@earendil-works/pi-durable`, `@earendil-works/pi-ai` and
`@earendil-works/chord` from
[Earendil Works Pi](https://github.com/earendil-works/pi) (MIT,
`Copyright (c) 2025 Mario Zechner`), `typebox` (MIT), `undici` (MIT), `ws`
(MIT) and `zod` (MIT), and their dependencies under MIT, Apache-2.0, BSD-2-Clause,
BSD-3-Clause, ISC, 0BSD and Unlicense terms. The
[Claude Agent SDK](https://github.com/anthropics/claude-agent-sdk-typescript)
is © Anthropic PBC and used under
[Anthropic's terms](https://code.claude.com/docs/en/legal-and-compliance). Each
package's license and notice files remain in the bundled `node_modules`.

The in-container helper (`bots/helper/`) adapts Pi Bot's environment agent.
Bot containers are built at run time from `bots/image` on Ubuntu LTS,
with Python, git, build tools, tini and Chromium's system libraries, and
their toolchain from `bots/image/toolchain` (Chromium, Playwright and Node.js),
installed from their official distributions inside the bot engine; their
licenses and notices remain in each image under `/usr/share/doc` and in the
toolchain's installed packages.
No container image is shipped in the app.

## Woven VM guest and bot engines

On Apple silicon Macs, the Woven VM downloads the pinned
[Ubuntu LTS server cloud image](https://cloud-images.ubuntu.com/releases/)
for arm64 from Canonical on first run (`app/VMHelper/guest-version.json`
records its URL, serial, size and SHA-256, which is checked before use). The
image is not redistributed in the app. Ubuntu is a trademark of Canonical Ltd.;
the image's packages remain under their own licenses, listed in the guest under
`/usr/share/doc/*/copyright`. Woven Matter converts the image to a raw disk and
configures it through cloud-init; it does not modify the packages in the image.

Inside the guest, Docker Engine (Docker CE, containerd, runc and their plugins)
is installed unmodified from [Docker's signed apt repository](https://download.docker.com/linux/ubuntu)
at the versions pinned in `guest-version.json`. The app bundles only Docker's
public repository signing key (`Resources/WovenVM/docker-archive-keyring.asc`),
verified by fingerprint and SHA-256. On Linux machines, `bots/engine/bots-engine.py`
installs Docker's official static binaries, pinned with SHA-256 in that script. Docker Engine (Moby) is licensed under
Apache-2.0, containerd and runc under Apache-2.0; their licenses ship with the
packages and archives. Docker is a trademark of Docker, Inc.

## Sparkle

https://github.com/sparkle-project/Sparkle

Copyright (c) 2006-2013 Andy Matuschak.
Copyright (c) 2009-2013 Elgato Systems GmbH.
Copyright (c) 2011-2014 Kornel Lesiński.
Copyright (c) 2015-2017 Mayur Pawashe.
Copyright (c) 2014 C.W. Betts.
Copyright (c) 2014 Petroules Corporation.
Copyright (c) 2014 Big Nerd Ranch.
All rights reserved.

Permission is hereby granted, free of charge, to any person obtaining a copy of
this software and associated documentation files (the "Software"), to deal in
the Software without restriction, including without limitation the rights to
use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of
the Software, and to permit persons to whom the Software is furnished to do so,
subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS
FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER
IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

=================
EXTERNAL LICENSES
=================

bspatch.c and bsdiff.c, from bsdiff 4.3 <http://www.daemonology.net/bsdiff/>:

Copyright 2003-2005 Colin Percival
All rights reserved

Redistribution and use in source and binary forms, with or without
modification, are permitted providing that the following conditions
are met:
1. Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.
2. Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in the
   documentation and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE AUTHOR ``AS IS'' AND ANY EXPRESS OR
IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
ARE DISCLAIMED.  IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY
DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS
OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT,
STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING
IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
POSSIBILITY OF SUCH DAMAGE.

--

sais.c and sais.h, from sais-lite (2010/08/07) <https://sites.google.com/site/yuta256/sais>:

The sais-lite copyright is as follows:

Copyright (c) 2008-2010 Yuta Mori All Rights Reserved.

Permission is hereby granted, free of charge, to any person
obtaining a copy of this software and associated documentation
files (the "Software"), to deal in the Software without
restriction, including without limitation the rights to use,
copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the
Software is furnished to do so, subject to the following
conditions:

The above copyright notice and this permission notice shall be
included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES
OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR
OTHER DEALINGS IN THE SOFTWARE.

--

Portable C implementation of Ed25519, from https://github.com/orlp/ed25519

Copyright (c) 2015 Orson Peters <orsonpeters@gmail.com>

This software is provided 'as-is', without any express or implied warranty. In no event will the
authors be held liable for any damages arising from the use of this software.

Permission is granted to anyone to use this software for any purpose, including commercial
applications, and to alter it and redistribute it freely, subject to the following restrictions:

1. The origin of this software must not be misrepresented; you must not claim that you wrote the
   original software. If you use this software in a product, an acknowledgment in the product
   documentation would be appreciated but is not required.

2. Altered source versions must be plainly marked as such, and must not be misrepresented as
   being the original software.

3. This notice may not be removed or altered from any source distribution.

--

SUSignatureVerifier.m:

Copyright (c) 2011 Mark Hamlin.

All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted providing that the following conditions
are met:
1. Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.
2. Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in the
   documentation and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE AUTHOR ``AS IS'' AND ANY EXPRESS OR
IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
ARE DISCLAIMED.  IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY
DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS
OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT,
STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING
IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
POSSIBILITY OF SUCH DAMAGE.

## Swift packages

The background server uses [SwiftNIO](https://github.com/apple/swift-nio) for
its WebSocket server and client, with its dependencies
[Swift Atomics](https://github.com/apple/swift-atomics),
[Swift Collections](https://github.com/apple/swift-collections) and
[Swift System](https://github.com/apple/swift-system). On Linux it also uses
[Swift Crypto](https://github.com/apple/swift-crypto) and its dependency
[Swift ASN.1](https://github.com/apple/swift-asn1) in place of Apple's
CryptoKit. The selections are recorded in `server/Package.resolved` and
`app/Package.resolved`. All are licensed under the Apache License 2.0,
copyright Apple Inc. and the respective project authors. The Linux server
statically links [SQLite](https://www.sqlite.org), which is in the public
domain.

### Linux io_uring header

Swift System includes an adapted `io_uring.h` from
[liburing](https://github.com/axboe/liburing) under the MIT license.

Copyright (C) 2019 Jens Axboe
Copyright (C) 2019 Christoph Hellwig

Copyright 2020 Jens Axboe

Permission is hereby granted, free of charge, to any person obtaining a
copy of this software and associated documentation files (the
"Software"), to deal in the Software without restriction, including
without limitation the rights to use, copy, modify, merge, publish,
distribute, sublicense, and/or sell copies of the Software, and to
permit persons to whom the Software is furnished to do so, subject to
the following conditions:

The above copyright notice and this permission notice shall be included
in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS
OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY
CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,
TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE
SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
