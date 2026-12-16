// `node:crypto` for default-agent's usage.mjs, which needs only `randomUUID`.
export const randomUUID = () => globalThis.crypto.randomUUID();
