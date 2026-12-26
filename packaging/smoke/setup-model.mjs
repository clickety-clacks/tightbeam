import http from 'node:http';

const model = 'compat-fixture';
http.createServer(async (request, response) => {
  if (request.method === 'GET' && request.url === '/v1/models') {
    response.writeHead(200, { 'content-type': 'application/json' });
    return response.end(JSON.stringify({
      object: 'list', data: [{ object: 'model', id: model, owned_by: 'scratch', context_window: 32768 }],
    }));
  }
  if (request.method !== 'POST' || request.url !== '/v1/chat/completions') {
    return response.writeHead(404).end();
  }
  let body = '';
  for await (const chunk of request) body += chunk;
  // "Please run this command: PATH" makes the agent run PATH with its bash tool.
  const last = JSON.parse(body).messages?.at(-1);
  const file = last?.role === 'user' && JSON.stringify(last.content).match(/Please run this command: ([\w./-]+)/)?.[1];
  response.writeHead(200, { 'content-type': 'text/event-stream' });
  const send = (choices, usage) => {
    const packet = { id: 'fixture', object: 'chat.completion.chunk', created: 0, model, choices, usage };
    response.write('data: ' + JSON.stringify(packet) + '\n\n');
  };
  const delta = file
    ? { role: 'assistant', tool_calls: [{ index: 0, id: 'call_upgrade', type: 'function',
      function: { name: 'bash', arguments: JSON.stringify({ command: `bash ${file}` }) } }] }
    : { role: 'assistant', content: 'setup fixture reply' };
  send([{ index: 0, delta, finish_reason: null }]);
  send([{ index: 0, delta: {}, finish_reason: file ? 'tool_calls' : 'stop' }], {
    prompt_tokens: 1, completion_tokens: 1, total_tokens: 2,
  });
  return response.end('data: [DONE]\n\n');
}).listen(25502, '127.0.0.1');

