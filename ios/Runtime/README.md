# On-device Pi Durable

Quick Chat runs the real `@earendil-works/pi-durable` SDK inside the app, in
JavaScriptCore. The bundle (`ios/Sources/PiDurableRuntime/Resources/pi-durable.js`)
is built from the release `default-agent/package-lock.json` locks, the same one
the server's Pi Durable runs. The app ships no Node and downloads no code, so
an SDK update reaches the device only in a new app build.

```sh
(cd default-agent && ../scripts/with-pinned-node.sh npm ci)
(cd ios/Runtime && ../../scripts/with-pinned-node.sh npm ci)   # esbuild
scripts/with-pinned-node.sh node scripts/build-ios-pi-runtime.mjs [--check]
```

The script writes the bundle, `provenance.json` (the SDK release and the
packages bundled), the notices' heading and `MobileInference/PiSDKVersion.swift`.
`--check` verifies the committed files match.

## Sources

- `entry.js`: one conversation per context. It opens the SDK's stock SQLite
  storage under the conversation's table prefix, as a machine's Pi Durable
  does, saves each compaction summary's usage with `default-agent/src/usage.mjs`,
  registers the host's tools, and drives turns: send, steer (the SDK's own
  mid-turn input, `whenBusy: "steer"`), interrupt (`abort`), configure and close.
- `sqlite.js`: the SDK's portable SQLite database over the host's connection,
  each statement a host call.
- `turns.js`: folds what the conversation shows into the host's events. It
  runs `default-agent/src/projection.mjs`, the server's own projection of a
  Pi Durable conversation, unchanged, and finishes each message, thinking
  block and tool call once, in order.
- `platform.js`: the Web APIs the SDK needs (timers, URL, TextEncoder, crypto,
  AbortController), backed by Swift.
- `inference-stream.js`: hands pi-ai's stream to the native inference closure
  and ends it with an error if the closure fails.

Node built-ins the shared `default-agent` modules import in code the bundle
never reaches stay external; the build fails if any survives tree shaking.
`usage.mjs` takes `randomUUID` from `node:crypto`, which the build gives it
from `node-crypto.js`, the Web Crypto one.

## Host contract

`PiDurableRuntime` (Swift) opens a `PiDurableSession` per conversation. Every
conversation is in `<directory>/pi-durable.sqlite`, the file and layout a
machine's Pi Durable keeps: the SDK's stock tables under `s` and the
conversation's identifier without dashes, and `woven_usage`. Reopening a
conversation continues it. A run that a close or a relaunch cut short
is settled as aborted on open, not continued: the host has saved that turn as
stopped, and the next message starts a turn. Each open conversation has its
own connection, which runs its statements on a thread of its own, and one
conversation is open once at a time. Credentials never enter JavaScript or the store: the
inference closure receives pi-ai's `{model, context, options, scope}` and emits
pi-ai events. Tools are the host's closure, except `ask_user`, which surfaces
as a prompt the person answers. Tests (`swift test --package-path ios`) use a
stand-in model and never call a provider.
