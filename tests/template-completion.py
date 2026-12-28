"""Run with python3 tests/template-completion.py build/mois-lsp."""
import json
from pathlib import Path
import signal
import subprocess
import sys

server = subprocess.Popen([sys.argv[1]], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
signal.alarm(75)
sequence = 0

def rpc(method, params, notification=False):
    global sequence
    sequence += 1
    message = dict(jsonrpc="2.0", method=method, params=params)
    if not notification:
        message['id'] = sequence
    data = json.dumps(message).encode()
    server.stdin.write(b"Content-Length: %d\r\n\r\n" % len(data) + data)
    server.stdin.flush()
    if notification:
        return
    while True:
        header = server.stdout.readline()
        if not header:
            raise RuntimeError("LSP stopped")
        length = int(header.split(b":")[1])
        assert server.stdout.readline() == b"\r\n"
        reply = json.loads(server.stdout.read(length))
        if reply.get('id') == sequence:
            return reply['result']

def complete(line):
    uri = Path(f'/tmp/template-{sequence}.moi').as_uri()
    head = "package demo\nimport moilang.library.net.routing.HttpRoute\nfunc main(): int32 {\n"
    body = head + line.replace('|', '') + '\nreturn 42\n}\n'
    doc = dict(uri=uri, text=body, languageId='moi', version=1)
    rpc("textDocument/didOpen", dict(textDocument=doc), True)
    column = len(line.split('|')[0].encode('utf-16-le')) // 2
    reply = rpc("textDocument/completion", dict(textDocument=dict(uri=uri),
                position=dict(line=3, character=column), context=dict(triggerKind=1)))
    rpc("textDocument/didClose", dict(textDocument=dict(uri=uri)), True)
    return {item['label']: item.get('textEdit',{}).get('newText') for item in reply['items']}

try:
    caps = dict(textDocument=dict(completion=dict(completionItem=dict(snippetSupport=True))))
    rpc("initialize", dict(processId=None, rootUri=None, capabilities=caps))
    rpc("initialized", {}, True)
    values = complete('HttpRoute.GET<User>("/café/|")')
    assert values.get('path parameter') == ':${1:id}:${2:int32}', list(values)[:8]
    assert 'optional path parameter' in values
    for verb in ['GET','POST','PUT','DELETE','PATCH','HEAD','CONNECT','OPTIONS','TRACE']:
        values = complete('HttpRoute.' + verb + '<User>("/a/:id:int64?/:page:int32", |)')
        label = 'Generate ' + verb + ' handler'
        assert label in values, (verb, list(values)[:8])
        assert values[label].startswith('(request: HttpRequest<User>, id: int64, page: Option<int32>) ->'), values[label]
    assert 'path parameter' not in complete('Other.GET<User>("/users/|")')
    assert 'Generate POST handler' not in complete('HttpRoute.POST<User>("/:id:int32/:id:int32", |)')
    print("Template completion passed")
finally:
    server.terminate()
    server.wait()
