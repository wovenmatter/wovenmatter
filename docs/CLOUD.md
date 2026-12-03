# Cloud workspaces

A cloud workspace is a remote workspace that Woven Matter hosts for the
person. It is an always-on Linux machine at [boat](https://boat.dev) with
persistent files. The person uses it exactly as they would one of their own
Linux machines. They sign in to Codex, Claude Code, Pi Durable, OpenCode or
Grok Build there, open folders, run sessions, and run their bots there if they
like. They choose a size and pay for that size each month. They do not need
Tailscale, SSH or a machine of their own that stays on.

[ARCHITECTURE.md](ARCHITECTURE.md#cloud-workspaces) holds the rules. This page
explains how it works.

## Plans

One definition, `CloudPlan.all` in `protocol/Sources/WovenProtocol/Cloud.swift`:

| Plan | Price | Processor | Memory | Storage | Bots running at once | boat size |
| --- | --- | --- | --- | --- | --- | --- |
| Starter | $20/month | 2 vCPUs | 4 GB | 51 GB | about 2 | `small` |
| Standard | $35/month | 4 vCPUs | 8 GB | 51 GB | about 5 | `default` |
| Pro | $65/month | 8 vCPUs | 16 GB | 111 GB | about 10 | `large` |

A workspace can hold any number of bots. The plan limits how many can run at
the same moment, and the figures above are estimates until they are measured.
Nothing enforces them.

## How a workspace is made

Settings → Workspaces → **Add cloud workspace**, then the plan, a name, and
(while cloud hosting is in testing) the person's own boat API key. The Mac's
server then does the following:

1. **Provisioning.** It creates a boat machine of the plan's size with no
   idle timeout (`ttlSeconds: null`) and waits until it runs. It then
   publishes port 47337 at `https://<name>-47337.on.boat.dev`.
2. **The link.** It makes a link key (32 random bytes) and saves it with the
   `wss://` address as a sealed secret named for the boat machine. It saves
   the secret before the install, so this Mac and the person's other Macs can
   reach the workspace as soon as its server runs. It uploads the key to the
   workspace as a file through boat's files API, never in a command, because
   boat records commands.
3. **The install.** It runs the same installer as Add workspace (packing,
   sending, Node, starting) through boat's command API instead of SSH:
   - The release is uploaded first, because boat's command input is limited
     to 5 MB.
   - Each command first turns on lingering and waits for the user's systemd
     manager, so `systemctl --user` works without a login.
   - The unit runs `woven-server … --cloud-link 0.0.0.0:47337 --cloud-plan
     PLAN --cloud-sandbox ID`.
4. **Connecting.** It waits up to three minutes until it has linked to the
   new server and that server's row (with its plan and boat machine) has
   arrived. It then names the machine as the person asked.

If any step fails, the boat machine is deleted and the link forgotten, so
nothing is left on the bill. When the server never answers over its link, the
error carries the end of its log first. The Mac keeps a record of a create
from before boat is asked until it ends, so a create cut short is cleaned up
when the Mac's server next starts. If boat's reply to the create is lost, the
create is asked again with the same idempotency key, which gets the same
machine rather than a second one. The record notes which boat API key made
it and is only ever cleaned up with that key. When this Mac no longer has that
key, the person is told what to delete in boat's dashboard.

Update server, Start, Stop, Restart and Logs work on a cloud workspace as on
any Linux workspace, through boat's API. Start first restarts the boat
machine when boat has stopped it. **Remove** deletes the boat machine and its
disk, forgets the link, and removes the machine everywhere. Before deleting,
it checks that boat labels the machine as a cloud workspace's and, while it
runs, that the server there is that workspace. A machine row can be written
by any machine, so the row alone never decides what is deleted. Only a Mac
that holds the boat API key can do these.

## How the machines reach it

The workspace is never on the person's tailnet. Its server runs with no
tailnet and listens only on its link, port 47337, which boat publishes over
HTTPS.

- **The proof.** Each handshake carries `Woven-Link-Role`,
  `Woven-Link-Machine` (the dialing machine's id), `Woven-Link-Time`,
  `Woven-Link-Nonce` and `Woven-Link-Proof`, an HMAC-SHA256 of the other
  four under the link key. The workspace upgrades only a valid proof:
  - It checks the code first, in constant time.
  - It refuses a time more than two minutes off.
  - It refuses a nonce it has already seen. Nonces are kept only once the
    code is valid.

  A handshake must finish within five seconds, and at most 64 may be
  unfinished at once. Anyone can reach the port, so a flood of unfinished
  handshakes can keep the Macs out while it lasts.

  Its `101` reply carries `Woven-Link-Reply`, an HMAC of that proof. The Mac
  checks the reply before it sends or serves anything.
- **Three connections per Mac, all dialed by the Mac.**
  - `peer`: the Mac's own pulls and calls.
  - `ui`: the Mac's UI.
  - `reverse`: the Mac serves this one as if the workspace had dialed it. The
    workspace pulls from the Mac over it, and its tools use it to reach the
    Mac. That is how a cloud bot starts an agent on a Mac, within its Woven
    MCP access, as a bot on another Mac would.

  Nothing listens on the Mac.
- **The UI never holds the key.** For each connection it asks its own Mac's
  server for a pass (`CloudLinkTicket`): the address, the headers and the
  reply to expect. The pass works once, within two minutes.
- **What a dropped `reverse` connection stops.** The workspace stops pulling
  from that Mac, and its tools cannot reach that Mac. The Mac's own pulls and
  its UI carry on. The Mac dials again with backoff, and the pulls catch up
  from their cursors.

## What persists

boat keeps the machine's disk. Everything under `/home/user` persists:

- the server and its library (`~/.local/share/woven-server`)
- the person's folders (`~/Woven Matter`)
- the harnesses' sign-ins
- the bots' engine and files

boat keeps a stopped machine's disk for at least 14 days. A resume is a
reboot. Enabled units start again, and the address is meant to stay the same,
which the live test should confirm.

## Trust

- **boat sees everything on the workspace.** It ends TLS and has root there,
  so it can see everything the workspace holds. That includes the person's
  synced API keys, the GitHub key and token, and harness sign-ins.
  This is the same trust a person gives any host of a machine.
- **The workspace is a full Woven machine.** It has the same power over the
  person's Macs as any of their machines. Its agents and bots can reach the
  Macs as the person's other workspaces can.
- **One key per workspace, held by all the person's machines.** All their
  machines hold the same key, as they all hold the same API keys today.
  Removing the workspace deletes its machine at boat, so nothing answers with
  that key any more. A key holder is trusted as any machine on the tailnet
  is: the role and machine id in its hello are not checked against its proof.
  Nonces are kept in memory, so a proof could be replayed within its two
  minutes after the workspace's server restarts. Only boat, which ends TLS,
  could see one to replay it.
- **The boat API key stays on one Mac.** It never syncs, so the workspace
  itself cannot spend money or create anything at boat. Only the UI on that
  Mac may ask its server to create a workspace, set the key or take a pass.
  Update, start, stop, the log and Remove of a cloud workspace are likewise
  carried out only when asked on that Mac itself, so no other machine, the
  workspace included, can make it use the key.

## Left for later

- **Woven Matter's own hosting.** The steps that come after this sketch:
  - Woven Matter's own boat account and a small control plane that creates
    and deletes machines.
  - Stripe billing by plan.
  - Sign-in with WorkOS or similar, in place of the person's boat API key.
- **Per-machine keys.** Each machine would prove itself with its own key pair
  (`machines.public_key`), so removing one machine revokes it alone.
- **Stopping and waking an idle workspace**, and how scheduled tasks and bots
  wake it.
- **Linking cloud workspaces to the person's Linux machines.** Today only Macs
  dial links.
- **The web and iPhone UIs, the Forum on cloud workspaces, and hosting the
  person's apps publicly.**
