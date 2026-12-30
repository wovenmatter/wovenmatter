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
devices, in the project's folder on that device. Before another device takes
over, it gives the preferred device about 30 seconds to reconnect. A device
catching up on a shared task after sleep or restart checks the same way. If it
cannot reach Tailscale, it waits and tries again. An online device that cannot
sync still counts as online. Update the devices so they can share new tasks,
edits and run history.

A timer or wake-up runs on its chat's device. A Linux machine keeps running
entries while your Macs are off. On a Mac, entries run while its Woven server
is running.

If every device that could run an entry was off when it came due, it runs once
when one of them is back, then carries on from its next time; missed runs are
not each repeated. An entry whose chat is busy is tried again a little later. A
one-time timer or wake-up is removed after it fires.

Channels can do all of this too, in their main chat and their threads. A timer
a channel sets prompts the chat it was set in, moves with the channel, and is
removed if you delete that thread. While you have the channel's **Timers** tools
off, or the channel is deleted but can still be restored, its timers wait. One
that came due meanwhile fires once when you turn them back on or restore the
channel. A task a channel creates runs in its own chat.

**Scheduled tasks** in the sidebar lists every task. You can create, edit and
delete tasks there, whichever device they prefer. Timers and wake-ups stay
with the chats that set them.

## Usage

On Mac, open **Usage** at the bottom of the sidebar and choose **Analytics**,
**Limits** or **Resources**. On iPhone and iPad, **Usage** has **Analytics** and
**Limits**.

**Analytics** shows the tokens used on your machines, by provider, model,
harness and reasoning level, over a range you choose. It counts everything
Codex, Claude Code, Grok Build, OpenCode and the Pi CLI did on each machine,
whether in Woven Matter or in the CLI or another app, as well as Pi Durable and
the channels. Each machine reads its own harnesses' history every two minutes, and
the records sync, so every machine sees all of it. A session that ran in Woven
Matter says so beside its harness. A machine that can't sync right now says so
instead of showing its usage.

Switch the graph to **API estimate** to see what the same usage would cost at
public API list prices. This is an estimate for comparison, not your bill.
Models with no known price show as **Unpriced**.

**Limits** shows the accounts signed in on your online Macs and Linux
machines. An account signed in on several machines appears once. Each bar
shows how much you have left. The mark shows how much would be left if you
used the allowance evenly until it resets.

On iPhone or iPad, tap **Limits** at the top of **Usage**. Connect a Mac or
Linux machine to see its live limits. Accounts used only for Pi Durable on
your phone or tablet don't appear here. On Mac, use **Manage subscriptions
and keys** to manage accounts in **Settings → Subscriptions & API Keys**.

### Resources

On Mac, choose **Resources** to compare CPU, memory and storage use across
your machines. Readings refresh every five seconds while the tab is visible.
Hiding or minimizing the window pauses updates. A warning appears at 85% used
and turns red at 95%.

Memory excludes reclaimable cache. Storage covers the volume holding Woven
Matter's data. Macs show the hottest CPU sensor they can read in °C alongside
the thermal state reported by macOS. If the sensors are unavailable, you’ll
still see the thermal state. Linux shows the hottest CPU or system chip
sensor it can read.

Open Woven Matter on an iPhone or iPad to see its CPU, memory and thermal
state while connected. These devices keep their storage readings private.

Next: [Channels](channels.md).
