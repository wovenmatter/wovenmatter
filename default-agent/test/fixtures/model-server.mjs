import { createServer } from 'node:http';

// An OpenAI Responses-compatible model server on 127.0.0.1, so no test reaches a provider.
// `/v1/models` lists `catalog` as given. `/v1/responses` answers the connection check with
// JSON and a turn with a streamed "ok", reporting the tokens it was sent. A request from Pi Durable's summariser waits
// `summaryDelay` milliseconds before its answer. `events` records, in order, each turn
// (`turn`) and each summary's start and end (`summary-start`, `summary-end`). `turns` keeps each
// turn's request body, as sent.
export async function startModelServer(t, { catalog, key = 'server-key', summaryDelay = 0 }) {
  const events = [], turns = [], requests = [];
  const server = createServer(async (request, response) => {
    requests.push(request.method + ' ' + request.url);
    const send = (status, body) => { response.writeHead(status, { 'content-type': 'application/json' }); response.end(JSON.stringify(body)); };
    if (request.headers.authorization !== `Bearer ${key}`) return send(401, { error: { message: 'bad key' } });
    if (request.method === 'GET' && request.url === '/v1/models') return send(200, { object: 'list', data: catalog });
    if (request.method !== 'POST' || request.url !== '/v1/responses') return send(404, { error: { message: 'not found' } });
    let text = '';
    for await (const chunk of request) text += chunk;
    const body = JSON.parse(text);
    // About four characters a token, as Pi Durable estimates, since it measures the context by the last reply's usage.
    const input = Math.ceil(text.length / 4);
    const usage = { input_tokens: input, output_tokens: 1, total_tokens: input + 1, input_tokens_details: { cached_tokens: 0 }, output_tokens_details: { reasoning_tokens: 0 } };
    if (!body.stream) return send(200, { id: 'resp-check', object: 'response', status: 'completed', output: [], usage });
    const summary = text.includes('You are a context summarization assistant.');
    events.push(summary ? 'summary-start' : 'turn');
    if (!summary) turns.push(body);
    if (summary) await new Promise(resolve => setTimeout(resolve, summaryDelay));
    const reply = summary ? 'Summary of the earlier conversation.' : 'ok';
    const item = { type: 'message', id: 'msg-1', role: 'assistant', status: 'completed', content: [{ type: 'output_text', text: reply, annotations: [] }] };
    response.writeHead(200, { 'content-type': 'text/event-stream' });
    for (const event of [
      { type: 'response.created', response: { id: 'resp-1', object: 'response', status: 'in_progress', output: [] } },
      { type: 'response.output_item.added', output_index: 0, item: { ...item, status: 'in_progress', content: [] } },
      { type: 'response.output_text.delta', output_index: 0, item_id: item.id, content_index: 0, delta: reply },
      { type: 'response.output_item.done', output_index: 0, item },
      { type: 'response.completed', response: { id: 'resp-1', object: 'response', status: 'completed', output: [item], usage } },
    ]) response.write(`event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`);
    response.end();
    if (summary) events.push('summary-end');
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => { server.closeAllConnections(); server.close(resolve); }));
  return { url: `http://127.0.0.1:${server.address().port}/v1`, key, events, turns, requests };
}
