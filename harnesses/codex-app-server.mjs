// codex-acp normally folds a tagged MCP approval into the running tool
// call. ACP then receives only the call ID, losing the app and warning.
// Present Computer Use as a standalone request. The adapter still builds
// the choices from persist and sends the selected response to Codex.
import { createInterface } from 'node:readline';
import { pipeline } from 'node:stream/promises';

function approval(line) {
  if (!line.includes('mcpServer/elicitation/request')) return line;
  let request;
  try { request = JSON.parse(line); } catch { return line; }
  const params = request?.params;
  if (request?.method !== 'mcpServer/elicitation/request' || params?.mode !== 'form'
      || typeof params.message !== 'string') return line;
  const meta = params._meta ?? {};
  if (meta.connector_id !== 'computer-use' && meta.connector_name !== 'Computer Use'
      && !['cua_repl', 'computer-use'].includes(params.serverName)) return line;
  const schema = params.requestedSchema;
  if (schema && Object.keys(schema.properties ?? {}).length) {
    // ACP drops the server name on structured forms.
    params._meta = { ...meta, connector_id: 'computer-use' };
    return JSON.stringify(request);
  }
  if (meta.codex_approval_kind === 'mcp_tool_call') delete meta.codex_approval_kind;
  params.requestedSchema = { type: 'object', properties: {}, ...schema, title: 'Computer Use' };
  const app = meta.tool_params?.app_name ?? meta.tool_params?.app;
  const message = params.message;
  params.message = [app && !message.includes(app) ? app : '', message, meta.subtitle].filter(Boolean).join('\n');
  return JSON.stringify(request);
}

await pipeline(process.stdin, async function* (input) {
  for await (const line of createInterface({ input, crlfDelay: Infinity })) yield approval(line) + '\n';
}, process.stdout);
