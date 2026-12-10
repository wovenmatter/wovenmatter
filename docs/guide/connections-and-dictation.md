# Connections and dictation

## Subscriptions and API keys

Open **Settings → Subscriptions & API Keys** to connect model providers and web
search. Account links in Usage and in Pi Durable's settings lead here.

**Sign in on** at the top chooses the machine. Subscription sign-ins (ChatGPT,
Claude and Grok) belong to the machine you sign in on and are never copied to
another one; sign in again on each machine that needs them. API keys are
shared with every machine.

**Sign in** shows the provider's steps beneath its row: ChatGPT shows a link
and code, and **Sign in with Claude** opens Anthropic's sign-in, after which you
paste the code it returns and choose **Continue**. Saved rows show the account
or key label and the date added, never the secret. **Remove** disconnects a
connection.

Pi Durable, the bots and Usage use these connections. Codex, Claude Code, Grok
Build and OpenCode keep their own sign-ins.

## GitHub

**Settings → GitHub** holds a shared SSH key, access token, and Git identity
for your agents and bots. **Generate a key** makes one, or **Paste an existing
private key**, then **Add key on GitHub** with the public key. The server uses
the SSH key on behalf of agents and bots.

Under **Access token**, choose **Create token on GitHub** to open the
fine-grained token page. Select the repositories the agents and bots need,
grant **Pull requests** read and write access to open and update pull
requests, and grant **Contents** read and write access if they need to push
over HTTPS. Back in Woven, choose **Add token** and paste the token.
**Replace token** saves a new value. **Remove token** stops Woven
from supplying it as your machines sync. Revoke the token on GitHub to
invalidate any copies.

GitHub CLI (`gh`) uses the token for commands such as `gh pr create`. Run
`gh api user` to check the account it reaches. Install GitHub CLI on each Mac
or Linux machine where agents need it. Bots have it already. Without a token
or a GitHub CLI sign-in of its own, `gh` tells the agent to ask you to add one
here. Git uses the token for GitHub HTTPS remotes and the SSH key for SSH
remotes. Without a token, the SSH key also handles GitHub HTTPS remotes.

**Where credentials go** controls access for each machine and bot. A bot
needs access on for itself and for the machine the bots run on. An enabled
agent or bot can read the token, so use a token limited to the repositories
and permissions it needs.

## Mac permissions

**Settings → Permissions & Access** lists the macOS permissions agents use on
this Mac, such as Accessibility and Screen Recording for the computer tool.
Choose **Allow** on each one, or **Allow all**. Some are switched on in System
Settings; if a row offers **Reopen**, reopen the app afterwards. See
[Mac access](../MAC_ACCESS.md).

## Dictation

Dictation uses Apple's on-device speech recognition on your Mac. No account or
API key is needed, and audio is never saved or sent anywhere.

Click the microphone in a conversation or note, or press **⇧⌘D** in the focused
editor. Allow microphone access the first time. Apple may need to download a
language the first time you use it; after that, dictation works offline.

Recording continues while you move between conversations and notes. Stop it in
the editor where the text belongs: the finished transcript is inserted at the
caret as one undoable edit, and it is never sent for you. If the text cannot
be inserted there, it is kept so you can insert or discard it.

**Settings → Dictation** sets the language; **Automatic** follows your preferred
languages. **History** lists your finished dictations, newest first. A
transcript is saved there when you stop recording; audio is not. History is
part of your library, so it syncs to your other machines.

Next: [Notes and data](notes-and-data.md).
