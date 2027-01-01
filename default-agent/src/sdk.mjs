import { readFileSync } from 'node:fs';

/** The bundled Pi Durable SDK's release. Chats and the channels run this copy, which changes only with Woven Matter. */
export const sdkVersion = JSON.parse(readFileSync(new URL('../node_modules/@earendil-works/pi-durable/package.json', import.meta.url), 'utf8')).version;
