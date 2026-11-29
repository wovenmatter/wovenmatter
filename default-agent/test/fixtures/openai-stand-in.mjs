// Loaded with `node --import` ahead of Pi Durable's control process: stands in for OpenAI's
// device code endpoints, as WOVEN_TEST_OPENAI says, so a sign-in test never reaches OpenAI.
const json = (status, body) => new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } });
const scenario = process.env.WOVEN_TEST_OPENAI;
globalThis.fetch = async url => {
  const address = String(url);
  // OpenAI won't issue a code at all.
  if (scenario === 'not-enabled') return json(404, { error: 'not found' });
  // OpenAI rejects a request for a reason that has nothing to do with the setting.
  if (scenario === 'bad-request') return json(400, { error: { code: 'invalid_request' } });
  // A code is issued; then OpenAI denies the sign-in, or is down.
  if (address.endsWith('/deviceauth/usercode')) return json(200, { device_auth_id: 'device-1', user_code: 'ABCD-1234', interval: 0 });
  if (scenario === 'denied') return json(400, { error: { code: 'deviceauth_denied' } });
  if (scenario === 'outage') return json(503, { error: 'unavailable' });
  throw new Error(`The test reached ${address}.`);
};
