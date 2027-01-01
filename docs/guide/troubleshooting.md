# Troubleshooting

| Problem | Start here |
| --- | --- |
| No agent in New chat | Check the agent in Settings → Agents, or the machine in Settings → Devices; install it, then sign in. **Set up harnesses** in Settings → Agents reopens the guided setup. |
| Installed but not ready | Installing and signing in are separate; check the agent's page in Settings → Agents. |
| A harness doesn't update | The message on its row says why: finish the chats, quit the program or Terminal window using it, or run the command shown. If the update ended without changing the version, run that command in Terminal to see more. |
| A project cannot be created | The machine for its first folder must be online. Choose an existing directory with **Link Existing**, or check the error shown. |
| A draft cannot use a project | Choose a project with a folder on the agent’s machine, or **No project**. Use the composer menus to move an existing chat. |
| A chat cannot continue | The harness no longer has its session. Choose **Continue** beside the notice to go on in the same chat. |
| Another machine is missing or offline | Confirm Tailscale is connected on both machines and on the same tailnet, and that Woven Matter (on a Mac) or its server (on Linux) is running there. Its chats show their saved messages until it is back. |
| A Mac stays offline though its Tailscale is connected | Update Tailscale on that Mac. In older releases of its standalone app, only an administrator's account can read which machines are on your tailnet. |
| A Linux install fails | Check that this Mac can reach the machine with SSH over Tailscale, that it runs systemd, and that it is x86_64 or arm64. The error says which step failed. |
| A machine says "Can't sync right now" | It runs another release, with a different library. Open Settings → Updates and update the machine that is behind. See [Updates](updates.md). |
| An agent can't use the microphone or other apps on a Mac | Open **Settings → Permissions & Access** on the Mac that runs the chat and choose **Allow**, or **Allow all**. If a row offers **Reopen**, reopen the app after switching the permission on in System Settings. |
| Channels won't start | The Channels list in the sidebar says what keeps them from running, such as their machine being unavailable. See [Channels](channels.md). |
| An app's data is out of date | The line above the app says why. While the machine with the data is offline, the app shows what it last showed on this device. |
| An app says its data script failed | Give the message to the agent that made the app. |
| Usage is missing | Check the provider's account in Settings → Subscriptions & API Keys. Missing data does not mean no usage. |

After a connection failure, check the last message before sending it again; the
agent may have received it.

## Get help

For a bug report, include your app version, macOS version, the agent or
harness, which machine the chat runs on, the steps, and the visible error. Use
**Copy diagnostic** when a harness row offers it. Remove credentials and
private content from any logs or screenshots, then open a
[GitHub issue](https://github.com/wovenmatter/wovenmatter/issues) or email
support@wovenmatter.com.

If you have a security issue, email [security@wovenmatter.com](mailto:security@wovenmatter.com).
