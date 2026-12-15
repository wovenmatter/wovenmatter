# Scheduled work and usage

## Scheduled tasks, timers and wake-ups

A scheduled task runs a prompt in an agent session at a set time, once or on
repeat, continuing the same session or starting a new one each run. A timer
prompts a chat again after a delay, once or on repeat. A wake-up prompts a
chat at a set time with a message the agent left for itself. Ask an agent to
set any of these up with the Woven tools; agents can also list, change and
delete them.

You can ask an agent to set the task's description, working directory,
harness, model, thinking level and access mode, then read back the saved
settings and full prompt. The session settings apply when a run starts a
new chat. A continuing chat keeps its current settings. If the harness
refuses a requested setting for a new chat, the task records an error
and leaves the prompt unsent.

A scheduled task belongs to a project and has a preferred device. It runs
there while that device is online, and otherwise on another of the project's
devices, in the project's folder on that device. A timer or wake-up runs on
its chat's device. A Linux machine keeps running entries while your Macs are
off. On a Mac, entries run while its Woven server is running.

If every device that could run an entry was off when it came due, it runs once
when one of them is back, then carries on from its next time; missed runs are
not each repeated. An entry whose chat is busy is tried again a little later. A
one-time timer or wake-up is removed after it fires.

**Scheduled tasks** in the sidebar lists every task. You can create, edit and
delete tasks there, whichever device they prefer. Timers and wake-ups stay
with the chats that set them.

## Usage

**Usage** has two pages.

**Analytics** shows the tokens used on your machines, by provider, model,
harness and reasoning level, over a range you choose. It counts everything
Codex, Claude Code, Grok Build, OpenCode and the Pi CLI did on each machine,
whether in Woven Matter or in the CLI or another app, as well as Pi Durable and
the channels. Antigravity's usage is not counted. Each machine reads its own harnesses' history every two minutes, and
the records sync, so every machine sees all of it. A session that ran in Woven
Matter says so beside its harness. A machine that can't sync right now says so
instead of showing its usage.

Switch the graph to **API estimate** to see what the same usage would cost at
public API list prices. This is an estimate for comparison, not your bill.
Models with no known price show as **Unpriced**.

**Limits** shows each saved account and the limits its provider reports, read
with this machine's sign-ins. Use **Manage subscriptions and keys** to add or
manage accounts in **Settings → Subscriptions & API Keys**. A limit the
provider does not report is never shown as zero or full.

Next: [Channels](channels.md).
