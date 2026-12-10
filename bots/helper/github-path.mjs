// Imported by the env agent and the supervisor, so everything the bot runs finds Woven's `gh`
// (bin/gh) before the system's. It lives in the helper because the container's /dev/shm, which
// holds the other GitHub files, is mounted noexec.
const bin = "/opt/woven-bot/bin";
process.env.WOVEN_GITHUB_BIN = bin;
process.env.PATH = `${bin}:${process.env.PATH ?? "/usr/bin:/bin"}`;
