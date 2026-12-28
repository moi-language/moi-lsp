#!/bin/sh
# Speaks a short LSP session to the Moilang server and checks the answers.
set -eu
SERVER=${1:-mois-lsp}
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
python3 - "$SERVER" "$ROOT" << 'PY'
import json, os, select, subprocess, sys, threading

server, root = sys.argv[1], sys.argv[2]
source = "\n".join([
    "package demo",
    "",
    "struct Point {",
    "    public var x: int",
    "    public var y: int",
    "",
    "    public method len(): int {",
    "        return x",
    "    }",
    "}",
    "",
    "func main(): int {",
    "    let p = Point(1, 2)",
    "    return p.len()",
    "}",
    "",
])

def position(text, needle):
    index = text.index(needle)
    line = text.count("\n", 0, index)
    previous = text.rfind("\n", 0, index)
    character = len(text[previous+1:index].encode("utf-16-le")) // 2
    return {"line": line, "character": character}

proc = subprocess.Popen(
    [os.path.abspath(server)],
    env={**os.environ, "PATH": ""},
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    bufsize=0,
)
stderr_text = []

def drain_stderr():
    stderr_text.append(proc.stderr.read().decode())

threading.Thread(target=drain_stderr, daemon=True).start()

def frame_bytes(message):
    body = json.dumps(message, indent=2 if message.get("method") == "initialize" else None,
                      ensure_ascii=message.get("method") != "textDocument/didOpen").encode()
    return ("Content-Length: %d\r\n\r\n" % len(body)).encode() + body

def send(message):
    frame = memoryview(frame_bytes(message))
    while frame:
        frame = frame[proc.stdin.write(frame):]
    proc.stdin.flush()

def read_message():
    header = b""
    while b"\r\n\r\n" not in header:
        ready, _, _ = select.select([proc.stdout], [], [], 60)
        if not ready:
            raise SystemExit("timed out waiting for a frame, have " + repr(header[:200]))
        chunk = os.read(proc.stdout.fileno(), 1)
        if not chunk:
            raise SystemExit("server closed stdout, have " + repr(header[:200]) + " stderr " + repr("".join(stderr_text)[:800]))
        header += chunk
    length = 0
    for line in header.decode().split("\r\n"):
        if line.lower().startswith("content-length:"):
            length = int(line.split(":", 1)[1].strip())
    body = b""
    while len(body) < length:
        ready, _, _ = select.select([proc.stdout], [], [], 60)
        if not ready:
            raise SystemExit("timed out waiting for %d body bytes, have %d" % (length, len(body)))
        chunk = os.read(proc.stdout.fileno(), length - len(body))
        if not chunk:
            raise SystemExit("server closed during body")
        body += chunk
    return json.loads(body)

next_id = 1

def request(method, params):
    global next_id
    message_id = next_id
    next_id += 1
    send({"jsonrpc": "2.0", "id": message_id, "method": method, "params": params})
    while True:
        message = read_message()
        if message.get("id") == message_id:
            return message

def notify(method, params):
    send({"jsonrpc": "2.0", "method": method, "params": params})

failures = []

def check(name, cond):
    if cond:
        print("PASS", name, flush=True)
    else:
        print("FAIL", name, flush=True)
        failures.append(name)

uri = "file:///tmp/Point.moi"
opened = {
    "textDocument": {
        "uri": uri,
        "languageId": "moislang",
        "version": 1,
        "text": source,
    }
}
init = request("initialize", {
    # Force the initialization frame across multiple native reads.
    "initializationOptions": {"padding": "x" * 17000, "moilRunLenses": True},
    "processId": None,
    "rootUri": "file://" + root,
    "capabilities": {"textDocument": {"completion": {"completionItem": {"snippetSupport": True, "labelDetailsSupport": True}}}},
})
with open(os.path.join(root, "VERSION")) as version_file:
    check("server version", init["result"]["serverInfo"]["version"] == version_file.read().strip())
check("server identifies as Moi", init["result"]["serverInfo"]["name"] == "Moi")
caps = init.get("result", {}).get("capabilities", {})
check("initialize", caps.get("hoverProvider") is True and caps.get("definitionProvider") is True)
check("request full text on save", caps["textDocumentSync"]["save"] == {"includeText": True})
notify("initialized", {})
import pathlib, tempfile
with tempfile.TemporaryDirectory(dir=os.path.join(root, "build")) as workspace:
    folder = pathlib.Path(workspace)
    (folder / "src").mkdir()
    (folder / "moislang.properties").write_text("root.package=sample\nsource.dir=src\n")
    (folder / "mod.lock").write_text("demo.math 1.0.0 Calculator " + "a"*64 + "\n")
    (folder / "cells.c").write_text("int add_one(int x) { return x + 1; }\n")
    (folder / "units.cpp").write_text("int value() { return 42; }\n")
    catalog = folder / "mpkg.native"
    native = ("# offline catalog\n"
              "c\tcell-math\tCellMath\tcells.c\n"
              "cpp\tcell-cpp\tCppMath\tunits.cpp\n"
              "rust\tcell-rs\tRustMath\thttps://raw.githubusercontent.com/org/repo/" + "a"*40 + "/lib.rs\t" + "b"*64 + "\n"
              "cpp\tmissing\tMissing\tmissing.cpp\n")
    catalog.write_text(native)
    package_uri = (folder / "src" / "Main.moi").as_uri()
    def package_items(line, column=None, reopen=True):
        if reopen:
            content = "package sample\n" + line + "\n"
            notify("textDocument/didOpen", {"textDocument": {"uri": package_uri, "languageId": "moislang", "version": 1, "text": content}})
        items = request("textDocument/completion", {
            "textDocument": {"uri": package_uri},
            "position": {"line": 1, "character": len(line) if column is None else column}
        })["result"]["items"]
        return {item["label"]: item for item in items}
    check("mpkg language choices", set(package_items("// mpkg add --native ")) == {"c", "cpp", "rust"})
    check("mpkg locked Moi package", "demo.math" in package_items("// mpkg add demo."))
    check("mpkg C source", set(package_items("mpkg add --native c cell")) == {"cell-math"})
    command = "// mpkg add --native cpp cell-"
    items = package_items(command + "oops", len(command))
    edit = items.get("cell-cpp", {}).get("textEdit", {})
    check("mpkg C++ full token edit", set(items) == {"cell-cpp"} and edit.get("newText") == "cell-cpp"
          and edit.get("range") == {"start": {"line": 1, "character": len(command)-5}, "end": {"line": 1, "character": len(command)+4}})
    items = package_items("// mpkg add --native rust ")
    check("mpkg Rust pinned download", set(items) == {"cell-rs"} and "download" in items["cell-rs"]["detail"])
    check("mpkg ignores missing source", set(package_items(command)) == {"cell-cpp"})
    for malformed in ("cpp\tcell-cpp\tOther\tunits.cpp\n", "c\tbad\tBad\t../cells.c\n", "c\tbad\tBad\tcells.c\tbad\n"):
        catalog.write_text(native + malformed)
        check("mpkg invalid catalog fails closed", not package_items(command, reopen=False))
    catalog.write_text(native.replace("cell-cpp", "cell-updated"))
    check("mpkg refreshes identical request", set(package_items(command, reopen=False)) == {"cell-updated"})
    check("mpkg logged command not expanded", "cell-math" not in package_items('let text = "mpkg add --native c '))
    check("Moi locked export", "demo.math.Calculator" in package_items("import demo.math.C"))
    check("uninstalled SDK omitted", "sample.CellMath" not in package_items("import sample.Cell"))
    (folder / "src" / "CellMath.moi").write_text("package sample\npublic class CellMath {}\n")
    check("installed SDK import", "sample.CellMath" in package_items("import sample.Cell", reopen=False))
    check("standard library imports preserved", "moilang.library.io.Console" in package_items("import moilang.library.io.Con"))
    notify("textDocument/didClose", {"textDocument": {"uri": package_uri}})
with tempfile.TemporaryDirectory(dir=os.path.join(root, "build")) as workspace:
    folder = pathlib.Path(workspace)
    contract = folder / "Rate.mon"
    frame = bytes.fromhex("4d4f4e01 0452617465 01 01 06666163746f72 010006 01 057363616c65 0101 01 03 001032")
    contract.write_bytes(frame)
    mon_uri = (folder / "Main.moi").as_uri()
    mon_text = "package demo\nimport demo.Rate\nfunc main(): int {\n    let rate = Rate()\n    rate.\n}\n"
    notify("textDocument/didOpen", {"textDocument": {"uri": mon_uri, "languageId": "moislang", "version": 1, "text": mon_text}})
    def mon_items():
        response = request("textDocument/completion", {"textDocument": {"uri": mon_uri}, "position": {"line": 4, "character": 9}})
        return {item["label"]: item for item in response["result"]["items"]}
    members = mon_items()
    check("MON class completion", "factor" in members and "scale" in members)
    contract.write_bytes(frame.replace(b"scale", b"times"))
    notify("workspace/didChangeWatchedFiles", {"changes": [{"uri": contract.as_uri(), "type": 2}]})
    changed = mon_items()
    check("MON contract refresh", "times" in changed and "scale" not in changed)
    contract.write_bytes(frame[:-1])
    notify("workspace/didChangeWatchedFiles", {"changes": [{"uri": contract.as_uri(), "type": 2}]})
    check("MON rejects truncated body", "times" not in mon_items())
    contract.write_bytes(frame)
    notify("workspace/didChangeWatchedFiles", {"changes": [{"uri": contract.as_uri(), "type": 2}]})
    check("MON repair", "scale" in mon_items())
    compact = bytes.fromhex("4d4f4e01 4452617465 01 01 06666163746f72 06 02 057363616c65 81 03 001032 046563686f 81 01 00")
    contract.write_bytes(compact)
    notify("workspace/didChangeWatchedFiles", {"changes": [{"uri": contract.as_uri(), "type": 2}]})
    items = mon_items()
    direct = items.get("echo", {}).get("detail", "")
    checked = items.get("scale", {}).get("detail", "")
    check("MON v1 direct signature", "int16" in direct and "int32" in direct and "Result" not in direct)
    check("MON v1 checked signature", "Result" in checked and "MonError" in checked)
    notify("textDocument/didClose", {"textDocument": {"uri": mon_uri}})
    contract.unlink()
    notify("workspace/didChangeWatchedFiles", {"changes": [{"uri": contract.as_uri(), "type": 3}]})
    # Produced by moil mon pack demo.Shop Item.moi Cart.moi -o Shop.mon
    library = folder / "Shop.mon"
    library.write_bytes(bytes.fromhex("""
4d4f4e01000100014511e569b31b0964656d6f2e53686f70000204497465
6d0000647061636b6167652085001b0d0a7075626c696320636c61737320
80002606207b0a20202020830018137661722070726963653a20696e7433
32203d20368800201a636f6e7374727563746f722829207b7d0a7d0a0443
6172740000c58e006c05696d706f727486007d002e8000708a008280003c
8e0082046974656d3a82009e003d8100070128299900850120208500c10d
6d6574686f6420746f74616c286e8300c600298300080e207b2072657475
726e20746869732e800067002e8100ee04202a206e208000cd
    """))
    cart_text = mon_text.replace("demo.Rate", "demo.Shop").replace("Rate()", "Cart()")
    notify("textDocument/didOpen", {"textDocument": {"uri": mon_uri, "languageId": "moislang", "version": 1, "text": cart_text}})
    cart = mon_items()
    check("MON library class", "item" in cart and "total" in cart)
    nested_call = cart_text.replace("rate.", "rate.item.")
    notify("textDocument/didChange", {"textDocument": {"uri": mon_uri, "version": 2}, "contentChanges": [{"text": nested_call}]})
    nested_items = request("textDocument/completion", {"textDocument": {"uri": mon_uri}, "position": {"line": 4, "character": 14}})
    check("MON library nested field", "price" in [item["label"] for item in nested_items["result"]["items"]])
    notify("textDocument/didClose", {"textDocument": {"uri": mon_uri}})
    external = folder / "external.mon"
    library.rename(external)
    notify("workspace/didChangeWatchedFiles", {"changes": [{"uri": library.as_uri(), "type": 3}]})
    props = folder / "moislang.properties"
    props.write_text("root.package=customer\nlibrary.paths=external.mon\n")
    notify("textDocument/didOpen", {"textDocument": {"uri": mon_uri, "languageId": "moislang", "version": 3, "text": cart_text.replace("package demo", "package customer")}})
    check("MON library.paths completion", "total" in mon_items())
    notify("textDocument/didClose", {"textDocument": {"uri": mon_uri}})
    props.unlink()
    external.unlink()
    notify("workspace/didChangeWatchedFiles", {"changes": [{"uri": external.as_uri(), "type": 3}]})
    # Compiler-emitted dictionary. Completion requires no cached MlBC or source.
    import hashlib
    dictionary = bytes.fromhex("""
4d4f4e010003000133c27c5fed3564623237666565616539313338313365
663664613436663037333265653936316666306665346464356133376364
3934366638353434356165313666303361200964656d6f2e53686f700002
044974656d00000000010000647061636b616765208500200d0a7075626c
696320636c6173732080002b06207b0a2020202083001813766172207072
6963653a20696e743332203d203688002017636f6e7374727563746f7228
29207b7d0a7d0a044361727480006f03020000a98e007105696d706f7274
860082002e8000758a00878000418e0087046974656d3a8200a3003d8100
0701282999008a0120208500c60d6d6574686f6420746f74616c286e8300
cb00298300088200b6
    """)
    pin = hashlib.sha256(dictionary).hexdigest()
    (folder / "libs").mkdir()
    (folder / "libs" / (pin + ".mon")).write_bytes(dictionary)
    (folder / "libs" / "mon.lock").write_text(pin + "\n")
    props.write_text("root.package=customer\n")
    notify("textDocument/didOpen", {"textDocument": {"uri": mon_uri, "languageId": "moislang", "version": 4, "text": cart_text.replace("package demo", "package customer")}})
    check("MON pinned dictionary without MlBC", "total" in mon_items())
    notify("textDocument/didClose", {"textDocument": {"uri": mon_uri}})
    props.unlink()
    (folder / "contracts").mkdir()
    nested = folder / "contracts" / "Rate.mon"
    nested.write_bytes(frame)
    nested_text = mon_text.replace("demo.Rate", "demo.contracts.Rate")
    notify("textDocument/didOpen", {"textDocument": {"uri": mon_uri, "languageId": "moislang", "version": 2, "text": nested_text}})
    check("MON nested completion", "scale" in mon_items())
    notify("textDocument/didClose", {"textDocument": {"uri": mon_uri}})
    notify("workspace/didChangeWatchedFiles", {"changes": [{"uri": nested.as_uri(), "type": 3}]})
notify("textDocument/didOpen", opened)
len_pos = position(source, "p.len()")
len_pos["character"] += 2
completion = request("textDocument/completion", {
    "textDocument": {"uri": uri},
    "position": len_pos,
})
labels = [item.get("label") for item in completion.get("result", {}).get("items", [])]
check("completion", "len" in labels and "x" in labels and "y" in labels)
definition = request("textDocument/definition", {
    "textDocument": {"uri": uri},
    "position": len_pos,
})
start = definition.get("result", {}).get("range", {}).get("start", {})
check("definition", definition.get("result", {}).get("uri") == uri and start.get("line") == source[:source.index("method len")].count("\n"))
hover = request("textDocument/hover", {
    "textDocument": {"uri": uri},
    "position": len_pos,
})
value = hover.get("result", {}).get("contents", {}).get("value", "")
check("hover", "method len" in value)
symbols = request("textDocument/documentSymbol", {"textDocument": {"uri": uri}})
names = [item.get("name") for item in symbols.get("result", [])]
check("symbols", "Point" in names and "main" in names)
def change(version, text):
    notify("textDocument/didChange", {
        "textDocument": {"uri": uri, "version": version},
        "contentChanges": [{"text": text}],
    })
    message = read_message()
    params = message.get("params", {})
    # A provider change can also publish diagnostics for earlier buffers.
    while message.get("method") == "textDocument/publishDiagnostics" and (
            params.get("uri") != uri or params.get("version", -1) < version):
        message = read_message()
        params = message.get("params", {})
    check("diagnostics version %d" % version,
          message.get("method") == "textDocument/publishDiagnostics"
          and params.get("uri") == uri and params.get("version") == version)
    return params["diagnostics"]

broken = """package demo
func main(): int {
    let text = "ação 😀"; let a: bool = 7
    let b = 3
    b = 4
    return b
}
"""
diagnostics = change(2, broken)
check("compiler diagnostics", [(d.get("source"), d.get("code")) for d in diagnostics]
      == [("moil", 4001), ("moil", 4005)])
check("UTF-16 diagnostic", diagnostics and diagnostics[0]["range"]["start"] == position(broken, "a: bool"))

nested = """package demo
/// Read the outer variable.
func main(): int {
    let value = 1
    {
        let value = 2
        let text = "ação 😀"; let copy = value
    }
    return value
}
"""
check("clear diagnostics", change(4, nested) == [])
def at(method, pos, **extra):
    return request("textDocument/" + method, {
        "textDocument": {"uri": uri}, "position": pos, **extra,
    })["result"]

inner = position(nested, "value = 2")
use = position(nested, "value\n")
check("UTF-16 definition", at("definition", use)["range"]["start"] == inner)
check("doc hover", "Read the outer variable" in at("hover", position(nested, "main"))["contents"]["value"])
inside = [item["label"] for item in at("completion", use)["items"]]
outside = [item["label"] for item in at("completion", position(nested, "return value"))["items"]]
check("completion shadowing", inside.count("value") == 1 and "text" in inside and "copy" not in inside)
check("completion scope exit", outside.count("value") == 1 and "copy" not in outside and "text" not in outside)
refs = at("references", inner, context={"includeDeclaration": False})
check("shadowed references", [r["range"]["start"] for r in refs] == [use])
foreign = "file:///tmp/Foreign.moi"
notify("textDocument/didOpen", {"textDocument": {
    "uri": foreign, "version": 1, "text": "package demo\nfunc value(): int { return 7 }\n",
}})
check("open publishes once from buffer", read_message()["params"]["uri"] == foreign)
notify("workspace/didChangeWatchedFiles", {"changes": [{"uri": uri, "type": 3}]})
notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 2},
                                 "contentChanges": [{"text": ""}]})
edits = at("rename", inner, newName="innerValue")["changes"]
check("local rename isolated", list(edits) == [uri] and
      [edit["range"]["start"] for edit in edits[uri]] == [inner, use])
tokens = request("textDocument/semanticTokens/full", {"textDocument": {"uri": uri}})["result"]["data"]
line = col = 0
spans = []
for i in range(0, len(tokens), 5):
    delta, char, length = tokens[i:i + 3]
    line += delta
    col = char if delta else col + char
    spans.append((line, col, length))
check("UTF-16 token", (6, 19, 9) in spans)

def span(text, needle):
    start = position(text, needle)
    return {"start": start, "end": {**start, "character": start["character"] +
                                     len(needle.encode("utf-16-le")) // 2}}

def fixes(text, name):
    return at("codeAction", position(text, name), range=span(text, name),
              context={"diagnostics": []})

# Compare actual LSP navigation to the self-hosted compiler's checked-in snapshot.
if os.environ.get("MOIL_FIXTURES"):
    # A nested empty object or array must consume only its own delimiter.
    # Include the request ID last, as some clients do, even on cache hits.
    for empty in ({}, []):
        send({"jsonrpc": "2.0", "method": "textDocument/semanticTokens/full",
              "params": {"textDocument": {"uri": uri}, "extra": {"empty": empty}},
              "id": 'cached-"id"'})
        cached = read_message()
        check("cached tokens and trailing ID " + str(empty),
              cached.get("id") == 'cached-"id"' and cached["result"]["data"] == tokens)
    fixtures = os.environ["MOIL_FIXTURES"]
    with open(os.path.join(fixtures, "AnalysisNamesSource.moi"), encoding="utf-8") as f:
        fixture = f.read()
    with open(os.path.join(fixtures, "expected/AnalysisNamesSource.schema4.json")) as f:
        expected = json.load(f)
    check("compiler fixture accepted", change(5, fixture) == [])
    refreshed = request("textDocument/semanticTokens/full", {"textDocument": {"uri": uri}})
    check("semantic cache invalidated after edit", refreshed["result"]["data"] != tokens)
    def from_byte(offset):
        prefix = fixture.encode()[:offset].decode()
        return {"line": prefix.count("\n"),
                "character": len(prefix.split("\n")[-1].encode("utf-16-le")) // 2}
    declarations = expected["symbols"] + expected["locals"]
    for row in expected["uses"]:
        if row["target"] < 0:
            continue
        target = declarations[row["target"]]
        definition = at("definition", from_byte(row["start"]))
        check("schema 4 definition at byte %d" % row["start"], definition and
              definition["uri"] == uri and definition["range"]["start"] == from_byte(target["start"]))

    # A line-only lowering error must not paint the entire statement.
    cases = """package demo
struct Point {
    public var x: int
}
func main(): int {
    let s = "😀"; let reader = JsonParser()
    let p = Point(1)
    let b = p.x + p.missing()
    let v = p.x + missingValue
    return reader.parse("ok")
}
""".replace("\n", "\r\n")
    errors = change(6, cases)
    targets = ["JsonParser", "missing", "missingValue", "parse"]
    check("focused lowering errors", [d["code"] for d in errors] == [3001] * len(targets))
    for error, target in zip(errors, targets):
        expected_range = span(cases, target)
        check("diagnostic on " + target, error["range"] == expected_range and
              target in error["message"])

    for version, (fragment, marker) in enumerate([('let x = "oops', '"'), ('let x = /*', '/*')], 7):
        text = "package demo\nfunc main(): int {\n    " + fragment + "\n    return 1\n}\n"
        errors = change(version, text)
        check("unclosed " + marker, errors and errors[0]["code"] == 1001 and
              errors[0]["range"] == span(text, marker) and "Unclosed" in errors[0]["message"])

    incomplete = "package demo\nfunc main(): int {\n    let x = p.\n    return 1\n}\n"
    errors = change(9, incomplete)
    caret = span(incomplete, "p.")["end"]
    check("missing identifier preserves caret", errors and errors[0]["code"] == 2001 and
          errors[0]["range"] == {"start": caret, "end": caret})

    def complete_after(text, needle):
        loc = span(text, needle)["end"]
        return {it["label"]: it for it in at("completion", loc)["items"]}

    path = "moilang.library.collections.map.LinearMap"
    demo = """package demo
func main(): int {
    let table = LinearMap<int, int>()
    table.put(3, 1)
    return table.count()
}
"""
    change(10, demo)
    options = complete_after(demo, "LinearM")
    item = options.get("LinearMap", {})
    edits = item.get("additionalTextEdits", [])
    check("library class auto-import", item.get("kind") == 7 and len(edits) == 1 and
          edits[0]["newText"].strip() == "import " + path)
    actions = fixes(demo, "LinearMap")
    check("library quick fix", len(actions) == 1 and actions[0]["edit"]["changes"][uri] == edits)
    imported = demo.replace("package demo", "package demo\nimport " + path)
    errors = change(11, imported)
    check("imported library diagnostics", not errors)
    check("library member", "put" in complete_after(imported, "table.pu"))
    check("hide private methods", "find" not in complete_after(imported, "table."))
    check("no duplicate import", not fixes(imported, "LinearMap<int, int>()") and
          "additionalTextEdits" not in complete_after(imported, "let table = LinearM")["LinearMap"])
    partial = "package demo\nimport moilang.library.collections.\n"
    change(12, partial)
    result = complete_after(partial, "collections.")
    check("import path", result.get(path, {}).get("textEdit") == {
        "range": span(partial, "moilang.library.collections."), "newText": path})
    builtin = "package demo\nimport moilang.library.runtime.process.ProcessArguments\nfunc main(): int { return ProcessArguments.count() }\n"
    change(13, builtin)
    runtime = complete_after(builtin, "ProcessArguments.")
    check("process arguments", "count" in runtime and "additionalTextEdits" not in runtime["count"])
    change(14, "package demo\n// LinearM")
    check("skip comments", not complete_after("package demo\n// LinearM", "LinearM"))
    missing = imported.replace("table.put", "table.unknown")
    errors = change(15, missing)
    check("unknown library member remains an error", len(errors) == 1 and
          errors[0]["range"] == span(missing, "unknown"))
    package_import = imported.replace(path, "moilang.library.collections.map")
    change(16, package_import)
    check("package import covers type", not fixes(package_import, "LinearMap<int, int>()") and
          "additionalTextEdits" not in complete_after(package_import, "let table = LinearM")["LinearMap"])
    windows = "package demo\r\nimport moilang.library.runtime.process.ProcessArguments // cli\r\nfunc main(): int { return Reg }\r\n"
    change(17, windows)
    regex_options = complete_after(windows, "return Reg")
    check("internal regex helper hidden", "RegexProgram" not in regex_options)
    for label in ("Regex",):
        edits = regex_options[label].get("additionalTextEdits", [])
        check("source file import for " + label, len(edits) == 1 and
              edits[0]["newText"] == "import moilang.library.text.Regex\r\n" and
              edits[0]["range"]["start"] == position(windows, "func main"))
    pointer = "package demo\nfunc main(): int { return SoloP }\n"
    change(18, pointer)
    check("builtin type", complete_after(pointer, "SoloP")["SoloPointer"]["detail"] ==
          "moilang.library.memory.pointer.SoloPointer")
    local_type = "package demo\nclass LinearMap {}\nfunc main(): int { let t = LinearMap() return 0 }\n"
    change(19, local_type)
    check("local type wins", not fixes(local_type, "LinearMap()") and
          "additionalTextEdits" not in complete_after(local_type, "let t = LinearM")["LinearMap"])
    # Unmarked classes are project-local even in an open compiler source.
    internal = "file:///tmp/InternalTool.moi"
    notify("textDocument/didOpen", {"textDocument": {
        "uri": internal, "version": 1,
        "text": "package mois.compiler.analysis\nclass AnalysisApi { public method analyze(): int { return 0 } }\n",
    }})
    read_message()
    for version, label in enumerate(("AnalysisApi", "compileSource", "readSource", "CallingConvention", "CompilerState"), 20):
        sample = "package demo\nfunc main(): int { return " + label + "() }\n"
        change(version, sample)
        check("hide internal " + label, label not in complete_after(sample, "return " + label[:5])
              and not fixes(sample, label))
    trait = "package demo\nfunc main(): int { return Readable() }\n"
    change(25, trait)
    suggestion = complete_after(trait, "Reada")["Readable"]
    check("builtin trait", suggestion["kind"] == 8 and
          fixes(trait, "Readable")[0]["edit"]["changes"][uri] == suggestion["additionalTextEdits"])
    notify("textDocument/didChange", {"textDocument": {"uri": internal, "version": 2},
        "contentChanges": [{"text": "package mois.compiler.analysis\npublic class AnalysisApi { public method analyze(): int { return 0 } }\n"}]})
    read_message()
    consumer = "package demo\nfunc main(): int { return AnalysisApi() }\n"
    change(26, consumer)
    check("public compiler class import suggestion", "AnalysisApi" in complete_after(consumer, "return Analy")
          and bool(fixes(consumer, "AnalysisApi")))
    for version, path in enumerate(("mois.compiler", "mois.compiler.analysis",
                                    "mois.compiler.analysis.AnalysisApi"), 27):
        api = "package demo\nimport " + path + "\nfunc main(): int { return 0 }\n"
        errors = change(version, api)
        check("ordinary import " + path, not errors)
    use = api.replace("return 0", "let api = AnalysisApi()\n return api.analyze()")
    change(30, use)
    check("public compiler methods", "analyze" in complete_after(use, "api."))
    fuzzy = "package demo\nfunc main(): int { return LnMp }\n"
    change(31, fuzzy)
    check("abbreviated public import", "LinearMap" in complete_after(fuzzy, "LnMp"))
    call = "package demo\nfunc combine(): int { return 0 }\nfunc main(): int {\n    let count = 1\n    return co\n}\n"
    change(32, call)
    options = complete_after(call, "return co")
    check("local before function", options["count"]["sortText"] < options["combine"]["sortText"])
    check("function snippet", options["combine"].get("insertText") == "combine($0)" and
          options["combine"].get("insertTextFormat") == 2)
    parens = call.replace("return co", "return co()")
    change(33, parens)
    check("preserve existing parentheses", "insertText" not in complete_after(parens, "return co")["combine"])
    scoped = call.replace("package demo", "package demo\nimport " + path).replace("return co", "return Lin")
    change(34, scoped)
    options = complete_after(scoped, "return Lin")
    check("imported before new import", options["LinearMap"]["sortText"] < options["LinkedMap"]["sortText"])
    example = 'package com.aggitech\n\nfunc main() {\n    Console.printline("Olá!")\n}\n'
    errors = change(35, example)
    check("missing console import", len(errors) == 1 and errors[0]["code"] == 4025 and
          errors[0]["range"] == span(example, "Console"))
    quick = fixes(example, "Console")
    edits = complete_after(example, "Cons")["Console"]["additionalTextEdits"]
    check("console quick fix and auto-import agree", len(quick) == 1 and
          quick[0]["edit"]["changes"][uri] == edits and len(edits) == 1 and
          edits[0]["newText"] == "import moilang.library.io.Console\n")
    check("console method auto-import", complete_after(example, "Console.")["printline"]["additionalTextEdits"] == edits)
    fixed = example.replace("\n\n", "\n" + edits[0]["newText"] + "\n")
    check("console import clears diagnostic", change(36, fixed) == [] and not fixes(fixed, "Console"))
    missing_runtime = "package demo\nfunc main(): int { return ProcessArguments.count() }\n"
    errors = change(37, missing_runtime)
    check("ProcessArguments needs its own import", len(errors) == 1 and errors[0]["code"] == 3001 and
          errors[0]["range"] == span(missing_runtime, "ProcessArguments"))
    annotation = "package demo\nfunc read(input: LocalDate): int { return 1 }\n"
    errors = change(38, annotation)
    check("missing type import", len(errors) == 1 and errors[0]["code"] == 4027 and
          errors[0]["range"] == span(annotation, "LocalDate") and len(fixes(annotation, "LocalDate")) == 1)
    check("imported type annotation", not change(39, annotation.replace("package demo",
          "package demo\nimport moilang.library.time.LocalDate")))

    model = "package com.aggitech.model\n\nclass User {\n    int id\n}"
    errors = change(40, model)
    check("field syntax diagnostic", len(errors) == 1 and errors[0]["code"] == 2001 and
          errors[0]["range"] == span(model, "int id") and "id: int" in errors[0]["message"])
    actions = fixes(model, "id")
    check("field syntax edit", len(actions) == 1 and actions[0]["edit"]["changes"][uri] ==
          [{"range": span(model,"int id"), "newText": "id: int"}])
    check("respect action kind", not at("codeAction", position(model, "id"), range=span(model, "id"),
          context={"diagnostics": [], "only": ["refactor"]}))
    correct = model.replace("int id", "id: int")
    check("model without routines", not change(41, correct))
    options = complete_after(correct, "id: i")
    check("type completion", "int" in options and "if" not in options and "import" not in options)
    check("unclosed model", any(e["code"] == 2001 for e in change(42, correct[:-1])))
    documented = """package demo
/**
 * Soma dois números.
 * @param left Primeiro valor
 * @param right Segundo valor
 * @return A soma
 * @example add(1, 2)
 */
public func add(left: int, right: int): int { return left + right }
func main(): int { return add(1) }
"""
    errors = change(43, documented)
    check("argument count", len(errors) == 1 and errors[0]["code"] == 4006 and
          "expects 2 arguments, received 1" in errors[0]["message"] and
          errors[0]["range"] == {**span(documented, "add(1)"), "end":position(documented, "(1) }")})
    def moidoc(text):
        return "Soma dois números" in text and "Primeiro valor" in text and "**Returns** A soma" in text and "/**" not in text
    check("Moidoc hover", moidoc(at("hover", position(documented,"add(1)"))["contents"]["value"]))
    check("Moidoc completion", moidoc(complete_after(documented, "return ad")["add"]["documentation"]["value"]))
    sig = at("signatureHelp", span(documented, "return add(")["end"])["signatures"][0]
    check("Moidoc signature", moidoc(sig["documentation"]["value"]) and
          sig["parameters"][1]["documentation"]["value"] == "Segundo valor")
    for v, args, count in [(44,"",0),(45,"add(1,2)",1),(46,"1,2,3",3)]:
        errors = change(v, documented.replace("return add(1)", "return add("+args+")"))
        check("arity "+args, len(errors) == 1 and "received "+str(count) in errors[0]["message"])

    method = """package demo
class Calculator {
    /// Combina dois valores.
    /// @param x Primeiro
    /// @param y Segundo
    public method sum(x: int, y: int): int { return x + y }
}
func main(): int {
    let c = Calculator()
    return c.sum(1)
}
"""
    errors = change(47, method)
    check("method arity excludes receiver", len(errors) == 1 and "expects 2 arguments, received 1" in errors[0]["message"])
    sig = at("signatureHelp", span(method, "c.sum(")["end"])["signatures"][0]
    check("line Moidoc", "Combina dois valores" in sig.get("documentation", {}).get("value","") and
          sig["parameters"][0]["documentation"]["value"] == "Primeiro")
    check("method hover parameters", "sum(x: int, y: int)" in at("hover", position(method, "sum(1)"))["contents"]["value"])
    check("parameter hint capability", caps.get("inlayHintProvider"))
    check("lens capability", caps["codeLensProvider"]["resolveProvider"])
    lenses = request("textDocument/codeLens", {"textDocument":{"uri":uri}})["result"]
    lens = next(x for x in lenses if x["data"]["name"] == "sum")
    check("deferred reference lens", "command" not in lens and lens["range"] == span(method, "sum"))
    command = request("codeLens/resolve", lens)["result"]["command"]
    check("bound reference lens", command["title"] == "1 reference in file")
    check("lens command", request("workspace/executeCommand", command).get("result", False) is None)
    check("corrected method", change(48, method.replace("c.sum(1)", "c.sum(1, 2)")) == [])
    check("reject stale lens", request("codeLens/resolve", lens)["error"]["code"] == -32801)

    partial = documented.replace("return add(1) }", "return add(1, ")
    change(49, partial)
    sig = at("signatureHelp", span(partial, "return add(1, ")["end"])
    check("Moidoc while typing", sig["activeParameter"] == 1 and
          sig["signatures"][0]["parameters"][1]["documentation"]["value"] == "Segundo valor")
    missing = model.replace("int id", "private var id int")
    change(50, missing)
    check("missing field colon", fixes(missing, "id")[0]["edit"]["changes"][uri][0]["newText"] == "id: int")
    receiver = """package com.aggitech.model
class User {
    id: int64
    public method new(id: int) {
        this.id = id;
    }
}
"""
    check("this in instance method", not change(51, receiver.replace("new(id: int)", "new(id: int64)")))
    setter = receiver.replace("new(id: int)", "setId(value: int64): void").replace("this.id = id;", "id = value")
    check("implicit field assignment", not change(52, setter))
    positional = "package demo\nclass User { id: int64 }\nfunc main(): int { let user = User(42) return 0 }\n"
    check("positional class constructor", not change(53, positional))
    explicit = setter.replace("setId", "new") + "func main(): int { let this = User(42)\n this.new(7)\n return 0 }\n"
    check("explicit this binding", not change(54, explicit))
    check("new is an ordinary method", "new" in complete_after(explicit, "this."))
    ctor = receiver.replace("method new(id: int)", "constructor(id: int64)") + "func main(): int { let user = User(42)\n return 0 }\n"
    check("explicit constructor", not change(55, ctor))
    members = complete_after(ctor, "this.")
    check("implicit receiver members", "id" in members and "constructor" not in members)
    field = span(ctor, "this.")["end"]
    check("field shadowed by parameter", at("definition", field)["range"]["start"] == position(ctor,"id: int64"))
    sig = at("signatureHelp", span(ctor, "User(")["end"])["signatures"][0]
    check("constructor signature", sig["label"] == "User(id: int64)")
    check("constructor hover parameters", "User(id: int64)" in at("hover", position(ctor, "User(42)"))["contents"]["value"])
    def hints(text, needle):
        return request("textDocument/inlayHint", {"textDocument": {"uri": uri}, "range": span(text, needle)})["result"]
    ctor_hints = hints(ctor, "User(42)")
    check("constructor argument hint", len(ctor_hints) == 1 and ctor_hints[0]["label"] == "id:" and
          ctor_hints[0]["position"] == position(ctor, "42") and ctor_hints[0]["kind"] == 2)
    errors = change(56, ctor.replace("User(42)", "User()"))
    check("constructor arity", any(d["code"] == 4006 and "expects 1 argument" in d["message"] for d in errors))
    args = 'package demo\nimport moilang.library.runtime.process.ProcessArguments\nfunc main(): int { let t = ProcessArguments.named("type") return 0 }\n'
    check("named argument", not change(57, args))
    errors = change(58, args.replace('"type"', 'true'))
    check("invalid runtime key", any(d["code"] == 4007 for d in errors))
    empty = "package com.aggitech.model\n\nclass User {\n   id: int64 = 0\n\n   public constructor() {\n\n   }\n}\n"
    partial = empty.replace("constructor() {", "constructor")
    errors = change(59, partial)
    check("incomplete constructor is not a field", any("parameter list" in d["message"] for d in errors)
          and not any("field 'constructor'" in d["message"] for d in errors))
    check("constructor snippet", complete_after(partial, "public constructor").get("constructor", {}).get("insertText", "").startswith("constructor($1)"))
    errors = change(60, empty.replace("constructor()", "constructor("))
    check("constructor closing parenthesis", any("Expected ')'" in d["message"] for d in errors))
    check("standalone empty constructor clears errors", not change(61, empty))
    check("zero argument construction", not change(62, empty + "func main(): int { let user = User() return 0 }\n"))
    check("constructor as field", not change(63, "package demo\nclass User { constructor: int }\n"))
    generic = """package demo
struct Pair<K, V> {
    var key: K
    var value: V
}
class Box<T> {
    value: T
    public constructor(value: T) { this.value = value }
    public method get(): T { return this.value }
    public method choose<U>(a: T, b: U): U { return b }
}
func select(pair: Pair<string, int>, other: int): int { return other }
func main(): int {
    let box = Box(Pair("id", 42))
    let copy = identity<Box<Pair<string, int>>>(box)
    let text = Box<string>("id")
    let answer = text.choose<int>("id", 42)
    let pair = copy.get()
    return select(Pair<string, int>("id", 42), answer)
}
func identity<T>(value: T): T { return value }
"""
    check("nested inferred and explicit calls", not change(64, generic))
    for needle in ["box =", "copy ="]:
        hover = at("hover", position(generic, needle))
        check("instantiated hover " + needle, "Box<Pair<string, int32>>" in hover["contents"]["value"])
    check("members of inferred result", "get" in complete_after(generic, "copy."))
    sig = at("signatureHelp", span(generic, 'Box<string>(')["end"])
    check("generic constructor signature", sig["signatures"][0]["label"].startswith("Box<string>("))
    sig = at("signatureHelp", span(generic, 'identity<Box<Pair<string, int>>>(')["end"])
    check("nested generic signature", "identity<T>" in sig["signatures"][0]["label"])
    sig = at("signatureHelp", span(generic, 'choose<int>("id", ')["end"])
    check("generic method active argument", sig["activeParameter"] == 1)
    sig = at("signatureHelp", span(generic, 'select(Pair<string, int>("id", 42), ')["end"])
    check("generic commas are not parameters", sig["activeParameter"] == 1 and len(sig["signatures"][0]["parameters"]) == 2)
    errors = change(65, generic.replace("choose<int>", "choose<int, string>"))
    check("generic type arity", any(d["code"] == 4030 and "type arguments" in d["message"] for d in errors))
    errors = change(66, "package demo\nclass Empty<T> {}\nfunc main(): int { let x = Empty() return 0 }\n")
    check("generic missing inference", any(d["code"] == 4031 and "infer" in d["message"] for d in errors))
    errors = change(67, """package demo
trait HasId { method id(): int }
class Plain {}
class Checked<T: HasId> { value: T }
func consume(x: Checked<Plain>): int { return 1 }
""")
    check("bound on unused signature", any(d["code"] == 4016 for d in errors))
    pending = """package demo
class User {
    id: int64
    public constructor(id: int64) { this.id = }
}
"""
    check("incomplete assignment", any(d["code"] == 2001 for d in change(68, pending)))
    point = span(pending, "this.id =")["end"]
    param = position(pending, "int64)")
    notify("textDocument/didChange", {
        "textDocument": {"uri": uri, "version": 69},
        "contentChanges": [
            {"range": {"start": point, "end": point}, "text": " id"},
            {"range": {"start": param, "end": {**param, "character": param["character"] + 5}}, "text": "int63"},
        ],
    })
    edited = pending.replace("this.id =", "this.id = id").replace("int64)", "int63)")
    errors = read_message()["params"]["diagnostics"]
    check("incremental assignment clears stale error", [(e["code"], e["range"]) for e in errors] ==
          [(4027, span(edited, "int63"))])
    check("correct integer width", any(edit["newText"] == "int64" for action in fixes(edited, "int63")
          for edit in action["edit"]["changes"][uri]))
    check("repair clears diagnostics", not change(70, edited.replace("int63", "int64")))
    deep = """package demo
class Leaf {
    name: string
    private named: int
    next: Leaf
}
class Root<T> {
    child: T
    public method current(): T { return this.child }
    public method needs(x: int): T { return this.child }
}
func make(): Leaf { return Leaf() }
func demo(root: Root<Leaf>, first: Leaf, second: Leaf, number: int, notice: string): string {
    return EXPR
}
"""

    def expression(version, expr, prefix=None):
        text = deep.replace("EXPR", expr)
        change(version, text)
        return complete_after(text, "return " + (expr if prefix is None else prefix))

    choices = expression(71, "na")
    check("deep top three distinct roots", [k for k in choices if "." in k] ==
          ["first.name", "second.name", "make().name"])
    check("deep filter and insertion", choices["make().name"]["filterText"] == "name" and
          choices["make().name"]["textEdit"]["newText"] == "make().name")
    reflection_members = {"typeOf", "fieldsOf", "methodsOf", "annotationsOf", "implements", "sizeOf", "hasField", "get"}
    choices = expression(72, "root.")
    check("instantiate field and result", choices["child"]["detail"] == "child: Leaf" and
          choices["current"]["detail"].endswith("): Leaf"))
    choices = expression(73, "root.na")
    check("deep field before nullary method", list(choices) ==
          ["child.name", "current().name", "child.next.name"])
    check("deep exclude required arguments and private fields", not any("needs" in k or "named" in k for k in choices))
    check("selector on field", [k for k in expression(74, "root.child.") if k not in reflection_members] == ["name", "next.name", "next"])
    check("selector on call", [k for k in expression(75, "root.current().") if k not in reflection_members] == ["name", "next.name", "next"])
    choices = expression(76, "n")
    check("expected return type before alphabetical", list(choices)[0] == "notice" and
          choices["first.name"]["sortText"] < choices["number"]["sortText"])
    choices = expression(77, "first.ne")
    check("recursive path bounded by member identity", "next.name" in choices and
          all("next.next" not in k for k in choices))
    choices = expression(78, "root.chXYZ", "root.ch")
    check("replace entire identifier", choices["child"]["textEdit"]["range"] ==
          span(deep.replace("EXPR", "root.chXYZ"), "chXYZ"))
    check("no comment chains", not expression(79, "// na"))
    check("no string chains", not expression(80, '"na"', '"na'))
    shadow = deep.replace("return EXPR", "let first = 1\n    return na")
    change(81, shadow)
    check("shadowed roots", "first.name" not in complete_after(shadow, "return na"))
    type_only = deep.replace("return EXPR", "let target: Le")
    change(82, type_only)
    types = complete_after(type_only, "target: Le")
    check("no deep chains in type positions", "Leaf" in types and not any("." in k for k in types))
    library = """package demo
import moilang.library.collections.map.Map
func main(): int {
    let entries = Map<string, int>()
    return cou
}
"""
    change(83, library)
    choices = complete_after(library, "return cou")
    check("imported deep method", "entries.count" in choices and
          choices["entries.count"]["textEdit"]["newText"] == "entries.count($0)")
    lookup = library.replace("return cou", "return entries.ge")
    change(84, lookup)
    get = complete_after(lookup, "entries.ge")["get"]
    check("imported generic arguments", "key: string" in get["detail"] and "missing: int" in get["detail"])
    check("negotiated label details", get.get("labelDetails", {}).get("detail", "").startswith("(key: string"))
    check("unterminated string", not expression(85, '"na'))
    check("no chain in a definition", not expression(86, "let na"))
    assigned = deep.replace("return EXPR", "let label: string = n")
    change(87, assigned)
    check("expected binding", next(iter(complete_after(assigned, "label: string = n"))) == "notice")
    argument = deep.replace("EXPR", "show(n)") + "func show(text: string): string { return text }\n"
    change(88, argument)
    check("expected parameter", next(iter(complete_after(argument, "show(n"))) == "notice")
    nested_type = deep.replace("return EXPR", "let target: Root<Le")
    change(89, nested_type)
    types = complete_after(nested_type, "target: Root<Le")
    check("nested type filter", "Leaf" in types and "let" not in types)
    check("identifier definition", not complete_after(nested_type, "func demo(ro"))
    wide = "package demo\nclass Leaf { name: string }\nfunc wide(" + ", ".join(
        "item%03d: Leaf" % i for i in range(132)) + ", nameLocal: string): string { return na }\n"
    change(90, wide)
    page = at("completion", span(wide, "return na")["end"])
    labels = [item["label"] for item in page["items"]]
    check("budget keeps direct results", page["isIncomplete"] and labels[0] == "nameLocal")
    check("deep lexical tie break", [k for k in labels if k.endswith(".name")] ==
          ["item004.name", "item005.name", "item006.name"])
    runtime_source = """package com.aggitech
import moilang.library.runtime.process.ProcessArguments
import moilang.library.io.Console

func main() {
    let argType = ProcessArguments.named("type")
    argType.

    Console.printline(argType)
}
"""
    for version, target in [(91, "argType."), (92, 'ProcessArguments.named("type").')]:
        text = runtime_source if version == 91 else runtime_source.replace(')\n    argType.', ').')
        errors = change(version, text)
        check("no lowering error for " + target, not any(d["code"] == 3001 for d in errors))
        hover = at("hover", position(text, "argType ="))
        check("inferred runtime string " + target, "argType: string" in hover["contents"]["value"])
        choices = complete_after(text, target)
        check("only valid string rewrites " + target, set(choices) == {"textBytes", "byteLength"} | reflection_members)
        check("preserve expression " + target, choices["byteLength"]["textEdit"] == {
            "range": span(text, target), "newText": "textBytes(" + target[:-1] + ").len()"})
    chains = """package demo
class Leaf {
    name: string
    public constructor(name: string) { this.name = name }
}
class Box<T> {
    value: T
    public constructor(value: T) { this.value = value }
    public method get(): T { return this.value }
    public method choose<U>(x: U): U { return x }
}
func identity<T>(x: T): T { return x }
func main(): int {
    let box = Box(Leaf("hi"))
    let result = EXPR
    return 0
}
"""
    for version, (expr, ty, name) in enumerate([
            ("identity(box).", "Box<Leaf>", "get"),
            ("identity(box).get().", "Leaf", "name"),
            ("identity<Box<Leaf>>(box).get().", "Leaf", "name"),
            ('box.choose(Leaf("a.b")).', "Leaf", "name"),
            ('Box(Box(Leaf("hello"))).get().get().', "Leaf", "name"),
            ('box.choose<string>("abc").', "string", "textBytes"),
            ("box.get().name.", "string", "byteLength"),
            ("box.get()\n    result.", "Leaf", "name"),
            ('textBytes("hi").', "int32[]", "get")], 93):
        text = chains.replace("EXPR", expr)
        change(version, text)
        options = complete_after(text, expr.split("\n")[-1])
        check("inferred selector " + expr, name in options and "func" not in options)
        hover = at("hover", position(text, "result ="))
        check("inferred initializer " + expr, "result: " + ty in hover["contents"]["value"])
        if ty == "Box<Leaf>":
            check("generic result substitutes member", options["get"]["detail"].endswith("): Leaf"))
        if ty == "int32[]":
            check("array get element", options["get"]["detail"].endswith("): int32"))
    partial = chains.replace("EXPR", "identity(box).get().na")
    change(102, partial)
    check("generic chain with partial member", list(complete_after(partial, "get().na")) == ["name"])
    imported_chain = chains.replace("package demo", """package demo
import moilang.library.collections.array.Array
import moilang.library.collections.map.Map""").replace("    let result", """    let entries = Map<string, Leaf>()
    let values = Array<Box<Leaf>>()
    let result""")
    for version, expr, member in [
            (103, "values.at(0, box).get().", "name"),
            (104, 'identity(entries).get("key", Leaf("backup")).name.', "textBytes"),
            (105, "identity(entries).", "get")]:
        text = imported_chain.replace("EXPR", expr)
        change(version, text)
        options = complete_after(text, expr)
        check("imported nested result " + expr, member in options)
        if member == "get":
            check("map result after identity", options[member]["detail"].endswith("missing: Leaf): Leaf"))
    eof = chains.split("EXPR")[0] + "identity(box).get()."
    change(106, eof)
    check("chain in unfinished block", "name" in complete_after(eof, "identity(box).get()."))
    console = """package com.aggitech
import moilang.library.runtime.process.ProcessArguments
import moilang.library.io.Console

func main() {
    let argType = Console.

    Console.printline(argType)
}
"""
    errors = change(107, console)
    console_pos = span(console, "Console.")["end"]
    check("incomplete class selector points at missing member", errors and
          errors[0]["code"] == 2001 and errors[0]["range"] == {"start": console_pos, "end": console_pos})
    options = at("completion", console_pos)["items"]
    check("all Console methods in incomplete initializer",
          [it["label"] for it in options] == ["print", "printline", "println", "readln"] and
          all(it["kind"] == 2 and not it.get("additionalTextEdits") for it in options))
    check("stable Console response", options == at("completion", console_pos)["items"])

    widget = """package demo
trait HasId { method number(): int }
class Widget<T> {
    public id: int
    public var name: string
    public let value: T
    private var secret: int
    public constructor(value: T) { this.value = value }
    public method get(): T { return this.value }
    private method hidden(): int { return 0 }
    public static method create(): int { return 0 }
    private static method internal(): int { return 0 }
    public method test(): int { INSIDE return 0 }
}
impl HasId for Widget<T> { method number(): int { return 1 } }
func inspect(item: Widget<string>): int {
    EXPR
    return 0
}
"""
    for version, expr in enumerate(["item.", "Widget.", "this."], 108):
        text = widget.replace("INSIDE", expr if expr == "this." else "").replace(
            "EXPR", "" if expr == "this." else expr)
        change(version, text)
        pos = span(text, "int { this." if expr == "this." else expr)["end"]
        options = at("completion", pos)["items"]
        members = {it["label"]: it for it in options}
        expected = {"id", "name", "value", "get", "number", "test"} | reflection_members
        if expr == "Widget.":
            expected = {"create"}
        if expr == "this.":
            expected.update(["secret", "hidden"])
        check("visible members " + expr, set(members) == expected and len(options) == len(expected))
        if expr == "item.":
            check("specialized property and method",
                  members["value"]["kind"] == 5 and members["get"]["kind"] == 2 and
                  all(members[n]["detail"].endswith(": string") for n in ["value", "get"]))

    def record_doc(package):
        return {"uri": "file:///tmp/" + package + "/Record.moi", "version": 1,
                "languageId": "moislang", "text": f"""package {package}
public class Record {{
    public var {package}Field: int
    private var secret: int
    public method {package}Method(): int {{ return 0 }}
    private method hidden(): int {{ return 0 }}
}}
"""}

    previous = None
    for version, order in [(111, ["alpha", "beta"]), (113, ["beta", "alpha"])]:
        for pkg in order:
            notify("textDocument/didOpen", {"textDocument": record_doc(pkg)})
            read_message()
        text = """package demo
import alpha.Record
import beta
func inspect(entry: Record): int {
    entry.
    return 0
}
"""
        change(version, text)
        pos = span(text, "entry.")["end"]
        options = at("completion", pos)["items"]
        check("explicit class import " + order[0], {it["label"] for it in options} ==
              {"alphaField", "alphaMethod"} | reflection_members and (previous is None or previous == options))
        previous = options
        ambiguous = text.replace("alpha.Record", "alpha")
        change(version + 1, ambiguous)
        check("ambiguous receiver " + order[0], not complete_after(ambiguous, "entry."))
        for pkg in order:
            notify("textDocument/didClose", {"textDocument": {"uri": record_doc(pkg)["uri"]}})
            read_message()

    input_source = """package demo
import moilang.library.io.Console
func main(): int {
    let name = Console.readln()
    Console.println(name)
    return 0
}
"""
    check("readln accepts no arguments", not change(115, input_source))
    read_hover = at("hover", position(input_source, "readln()"))["contents"]["value"]
    read_sig = at("signatureHelp", span(input_source, "Console.readln(")["end"])["signatures"][0]
    read_item = complete_after(input_source, "Console.")["readln"]
    check("Console documentation across LSP requests", "method readln(): string" in read_hover and
          read_sig["label"] == "method readln(): string" and read_sig["parameters"] == [] and
          "standard input" in read_hover and "standard input" in read_sig["documentation"]["value"] and
          read_item["documentation"] == read_sig["documentation"])
    check("readln has string result", complete_after(input_source, "Console.")["readln"]["detail"]
          == "method readln(): string")
    partial = input_source.replace("Console.println(name)", "name.")
    change(116, partial)
    check("readln inferred string", "textBytes" in complete_after(partial, "name."))
    binary = input_source.replace("moilang.library.io.Console", "moilang.library.runtime.files.Files")
    binary = binary.replace("Console.readln()", 'Files.readBytes("input.txt")').replace("Console.println(name)", "name.")
    change(117, binary)
    check("runtime byte reader completion", "readBytes" in complete_after(binary, "Files.readB"))
    check("byte array completion", "len" in complete_after(binary, "name."))
    byte_sig = at("signatureHelp", span(binary, "readBytes(")["end"])["signatures"][0]
    check("readBytes signature", "readBytes(path: string): int32[]" in byte_sig["label"])
    if os.path.isfile(os.path.join(fixtures, "projects/meta/Main.moi")):
        meta = """package example
import moilang.library.meta.MetaRecord
import moilang.library.meta.MoiSource
func main(): int {
    let fields = MetaRecord()
    fields.addField("id", "int")
    let source = MoiSource.emitStruct("Entry", fields)
    return 0
}
"""
        change(118, meta)
        sig = at("signatureHelp", span(meta, 'fields.addField("id", ')["end"])["signatures"][0]
        check("indexed parameter documentation", 'Simple type identifier, such as "string"' in
              sig["parameters"][1]["documentation"]["value"])
        check("indexed instance hover", "Adds one field" in at("hover", position(meta, "addField("))["contents"]["value"])
        check("indexed class hover", "ordered description" in at("hover", position(meta, "MetaRecord()"))["contents"]["value"])
        check("indexed block documentation", "in insertion order" in
              complete_after(meta, "MoiSource.")["emitStruct"]["documentation"]["value"])
    for v, (old, new) in enumerate([
            ("builtin.io.console", "moilang.library.io.Console"),
            ("builtin.runtime", "moilang.library.runtime.process.ProcessArguments"),
            ("builtin.memory.pointer.SoloPointer", "moilang.library.memory.pointer.SoloPointer")], 119):
        legacy = "package demo\nimport " + old + "\nfunc main(): int { return 0 }\n"
        errors = change(v, legacy)
        check("reject old namespace " + old, len(errors) == 1 and errors[0]["code"] == 4033 and
              errors[0]["range"] == span(legacy, old))
        check("replace old import " + old, fixes(legacy, old)[0]["edit"]["changes"][uri] ==
              [{"range": span(legacy, old), "newText": new}])
        check("no retired completion " + old, not complete_after(legacy, "import builtin."))
    paths = "package demo\nimport moilang.library.\n"
    change(122, paths)
    suggestions = complete_after(paths, "import moilang.library.")
    check("standard class paths", {"moilang.library.io.Console", "moilang.library.runtime.process.ProcessArguments",
          "moilang.library.memory.pointer.SoloPointer"} <= suggestions.keys())
    if os.path.isfile(os.path.join(fixtures, "projects/flow/Main.moi")):
        reflection = """package demo
import moilang.library.reflection.Reflection
class Entry { public var name: string }
func main(): int {
    let names = Reflection.fieldsOf<Entry>()
    return names.len()
}
"""
        check("reflection analysis", not change(123, reflection))
        methods = complete_after(reflection, "Reflection.")
        check("reflection queries", {"typeOf", "fieldsOf", "methodsOf", "annotationsOf",
              "implements", "sizeOf", "hasField", "get"} <= methods.keys())
        check("reflection documentation", "comptime for" in methods["fieldsOf"]["documentation"]["value"])
        check("reflection hover", "public field names" in at("hover", position(reflection, "fieldsOf"))["contents"]["value"])
        flow = """package demo
import moilang.library.flow.Flow
func main(): int {
    let data = Flow.from([1,2]).limit(1)
    return data.count()
}
"""
        check("flow analysis", not change(124, flow))
        options = complete_after(flow, "data.")
        check("flow operations", {"filter", "map", "count", "parallelForEach"} <= options.keys() and "branch" not in options)
        check("parallel documentation", "isolated chunks" in options["parallelForEach"]["documentation"]["value"])
        runtime_query = reflection.replace("let names = Reflection.fieldsOf<Entry>()",
                                           'let key = "name"\n    let names = Reflection.hasField<Entry>(key)').replace("return names.len()", "return 0")
        check("reflection opt-in diagnostic", any(d["code"] == 4035 for d in change(125, runtime_query)))
        check("annotated reflection", not change(126, runtime_query.replace("class Entry", "@Reflect\nclass Entry")))
        collected = """package demo
import moilang.library.flow.Flow
import moilang.library.collections.array.Array
func main(): int {
    let source = Array<int>()
    let list = Flow.fromList(source).distinct().sorted((a, b) -> a < b).toList()
    return list.count()
}
"""
        check("Flow collection analysis", not change(127, collected))
        check("Flow sources", {"fromList", "fromQueue", "fromSet", "fromValues"} <=
              complete_after(collected, "Flow.").keys())
        check("Flow collectors", {"toList", "toSet", "toMap"} <=
              complete_after(collected, "Flow.fromList(source).").keys())
        check("Flow list receiver", "append" in complete_after(collected, "list."))
        partial_header = """package demo
public static method keys<V>(data: Tree<V>): Flow {}
public method forEach(sink: IntConsumer): int {}
"""
        check("recover incomplete generic declarations", bool(change(128, partial_header)))
        check("collection analysis after recovery", not change(129, collected))
        mapped = collected.replace("Flow.fromList(source)", "source.flow().map((x) -> { return x * 2 })")
        check("Flow lambda analysis", not change(130, mapped))
        check("collection flow extension", "flow" in complete_after(mapped, "source."))
        check("chained flow extension", "map" in complete_after(mapped, "source.flow()."))
        strings = mapped.replace("Array<int>", "Array<string>").replace("x * 2", 'x + "!"').replace(".sorted((a, b) -> a < b)", "")
        check("string pipeline analysis", not change(131, strings))
        check("generic string flow", "Flow<string>" in complete_after(strings, "source.")["flow"]["detail"])
        ops = complete_after(strings, "source.flow().")
        check("string pipeline operations", "map" in ops and "sum" not in ops)
        check("generic callback detail", "func(string)" in ops["map"]["detail"])
        check("generic reducer detail", "func(A,string)" in ops["reduce"]["detail"].replace(" ", ""))
        instance = """package demo
class Entry { public var name: string = "Ana" }
func main(): int {
    let entry = Entry()
    let names = entry.fieldsOf()
    return names.len()
}
"""
        check("instance reflection without import", not change(132, instance))
        methods = complete_after(instance, "entry.")
        check("instance reflection methods", reflection_members <= methods.keys())
        check("instance reflection documentation", "comptime for" in methods["fieldsOf"]["documentation"]["value"])
        check("instance reflection hover", "public field names" in at("hover", position(instance, "fieldsOf"))["contents"]["value"])
        check("dynamic instance reflection requires opt-in", any(d["code"] == 4035 for d in change(133,
              instance.replace("let names", 'let key = "name"\n    entry.hasField(key)\n    let names'))))
        refs = """package demo
import moilang.library.reflection.Class
import moilang.library.reflection.Property0
import moilang.library.reflection.Property1
class Entry {
    public var title: string = "Ana"
    private var secret: int = 0
    public method label(suffix: string): string { return title + suffix }
    public method clear(): void {}
}
func main(): int {
    let entry = Entry()
    let key = Entry::title
    let current = entry::title
    let descriptor = Entry::class
    if key.get(entry) != current.get() { return 1 }
    return 0
}
"""
        check("reference analysis", not change(134, refs))
        fields = complete_after(refs, "Entry::")
        check("public reference fields", set(fields) == {"class", "title", "label"} and fields["title"]["detail"] == "Property1<Entry, string>" and fields["class"]["detail"] == "Class<Entry>")
        check("computed property detail", fields["label"]["detail"] == "Property2<Entry, string, string>" and "moilang.library.reflection.Property2" in fields["label"]["additionalTextEdits"][0]["newText"])
        check("bound property detail", complete_after(refs, "entry::")["title"]["detail"] == "Property0<string>")
        check("reference methods", "get" in complete_after(refs, "key."))
        check("private reference diagnostic", any(d["code"] == 4038 for d in change(135, refs.replace("Entry::title", "Entry::secret"))))
        check("string tasks", "parallelForEach" in ops and "forEachAsync" not in ops)
    # Source imports include the declared package and the .moi file stem.
    user_uri = "file:///tmp/models/User.moi"
    notify("textDocument/didOpen", {"textDocument": {
        "uri": user_uri, "version": 1,
        "text": "package com.aggitech.model\npublic class User { public var id: string }\n",
    }})
    read_message()
    user_consumer = "package com.aggitech.service\nfunc main(): int { let user = User(\"id\"); return 0 }\n"
    change(136, user_consumer)
    user_completion = complete_after(user_consumer, "User")['User']
    user_edits = user_completion.get("additionalTextEdits", [])
    check("source auto-import uses declared package and file name",
          len(user_edits) == 1 and user_edits[0]["newText"] == "import com.aggitech.model.User\n" and
          user_completion.get("detail") == "com.aggitech.model.User")
    user_actions = fixes(user_consumer, "User")
    check("source quick fix uses declared package and file name",
          len(user_actions) == 1 and user_actions[0]["edit"]["changes"][uri] == user_edits)
    user_imported = user_consumer.replace("package com.aggitech.service", "package com.aggitech.service\nimport com.aggitech.model.User")
    check("source import resolves in diagnostics", not change(137, user_imported))

    other_uri = uri
    from pathlib import Path
    uri = (Path(root) / "src/Main.moi").as_uri()
    sample = """package mois.lsp
func main(): int {
    let server = Server()
    server.serve()
    return server.exitCode
}
"""
    notify("textDocument/didOpen", {"textDocument": {"uri": uri, "version": 1, "text": sample}})
    errors = read_message()["params"]["diagnostics"]
    check("unopened sibling diagnostics", not errors)
    check("unopened sibling completion", "serve" in complete_after(sample, "server."))
    check("unopened sibling definition", (at("definition", position(sample, "Server")) or {}).get("uri", "").endswith("/Server.moi"))
    check("hide private sibling methods", "loadProject" not in complete_after(sample, "server."))
    typo = sample.replace("server.serve", "server.sreve")
    errors = change(2, typo)
    check("incorrect sibling method", len(errors) == 1 and errors[0]["range"] == span(typo, "sreve"))
    uri = (Path(root) / "src/ModelConsumer.moi").as_uri()
    real = "package mois.lsp\nfunc consume(facts: FileFacts, symbol: Symbol): int { return 0 }\n"
    notify("textDocument/didOpen", {"textDocument": {"uri": uri, "version": 1, "text": real}})
    check("same-package annotations across differently named files",
          read_message()["params"]["diagnostics"] == [])
    uri = (Path(root) / "src/Automobile.moi").as_uri()
    contract = "package cars\npublic interface Automobile { method beep(); }\n"
    notify("textDocument/didOpen", {"textDocument": {"uri": uri, "version": 1, "text": contract}})
    check("interface declaration", not read_message()["params"]["diagnostics"])
    uri = (Path(root) / "src/Car.moi").as_uri()
    car = "package cars\npublic class Car : Automobile {}\n"
    notify("textDocument/didOpen", {"textDocument": {"uri": uri, "version": 1, "text": car}})
    errors = read_message()["params"]["diagnostics"]
    check("missing sibling interface method", any(d["code"] == 4012 and "beep" in d["message"] and d["range"] == span(car, "Automobile") for d in errors))
    actions = fixes(car, "Automobile")
    check("implement sibling method", len(actions) == 1 and actions[0]["kind"] == "quickfix"
          and actions[0]["isPreferred"] and "beep" in actions[0]["title"])
    if actions:
        edit, = actions[0]["edit"]["changes"][uri]
        point = position(car, "}")
        check("insert inside class", edit["range"] == {"start": point, "end": point}
              and "public override method beep(): void {" in edit["newText"])
        implemented = car.replace("}", edit["newText"] + "}")
        check("applied implementation clears diagnostic", not change(2, implemented))
        check("no repeat implementation", not fixes(implemented, "Automobile"))
    wrong = car.replace("{}", "{ public override method beep(value: int): void {} }")
    change(3, wrong)
    check("avoid duplicate incompatible method", not fixes(wrong, "Automobile"))
    for version, keyword in enumerate(("implements", "extends"), 4):
        check("reject " + keyword, any(d["code"] == 4036 for d in change(version, car.replace(":", keyword))))
    local = ("package cars\r\ninterface Alarm { method ring(times: int, loud: bool): void; }\r\n"
             "class Clock : Alarm {\r\n    public method stop(): void {}\r\n}\r\n")
    errors = change(6, local)
    caret = position(local, "Alarm {\r")
    caret["character"] += 2
    actions = at("codeAction", caret, range={"start": caret, "end": caret},
                 context={"diagnostics": errors, "only": ["quickfix"]})
    check("local contract at caret", len(actions) == 1)
    if actions:
        edit, = actions[0]["edit"]["changes"][uri]
        check("copy parameters and CRLF", "public override method ring(times: int, loud: bool): void {" in edit["newText"]
              and "\n" not in edit["newText"].replace("\r\n", ""))
        check("preserve existing class members", edit["range"]["start"] == {"line": 4, "character": 0}
              and not change(7, local[:-3] + edit["newText"] + local[-3:]))
    generic = ("package cars\nclass Box<T> { public var item: T }\n"
               "interface Reader { method get(x: Box<int>): void; }\n"
               "class Test : Reader {\n\tpublic method stop(): void {}\n}\n")
    errors = change(8, generic)
    actions = at("codeAction", errors[0]["range"]["start"], range=errors[0]["range"],
                 context={"diagnostics": errors})
    check("generic contract argument", len(actions) == 1)
    if actions:
        edit, = actions[0]["edit"]["changes"][uri]
        check("preserve generic argument and tab indentation",
              edit["newText"].startswith("\tpublic override method get(x: Box<int>): void {\n\t\t")
              and not change(9, generic[:-2] + edit["newText"] + generic[-2:]))
    model = """package cars
import moilang.library.collections.array.Array
import moilang.library.collections.map.Map
class Car {}
//@example User(23)
//@return User
public class User {
    cars: Array<Car>
    index: Map<string, Array<Car>>
}
"""
    change(10, model)
    def hover_text(text, name):
        return (at("hover", position(text, name)) or {}).get("contents", {}).get("value", "")
    doc = hover_text(model, "User {")
    check("documentation order", doc.index("**Returns**") < doc.index("**Example**"))
    check("compact tagged Moidoc", "**Example**" in doc and "User(23)" in doc and "**Returns** User" in doc)
    doc = hover_text(model, "Array<Car>")
    check("specialized library hover and fence", "```moislang\nclass Array<Car>" in doc and "Resizable" in doc)
    check("nested library hover", "Map<string, Array<Car>>" in hover_text(model, "Map<string"))
    check("inner generic excludes outer bracket", "class Array<Car>\n" in hover_text(model, "Array<Car>>"))
    tagged = "package cars\n///@returns Car\n///@comment: Oi!\npublic class Car {}\n"
    change(11, tagged)
    doc = hover_text(tagged, "Car {")
    check("Moidoc comment tag", "**Returns** Car" in doc and "Oi!" in doc and "@comment" not in doc)
    tags = complete_after(tagged, "///@")
    check("all Moidoc tags", set(tags) == {"@param","@return","@returns","@example","@throws","@deprecated","@see","@comment"})
    check("Moidoc edit replaces marker and suffix", tags.get("@param", {}).get("textEdit") ==
          {"range": span(tagged, "@returns"), "newText": "@param"})
    check("Moidoc partial tag", set(complete_after(tagged, "///@ret")) == {"@return", "@returns"})
    partial = "package cars\n    /// @"
    change(12, partial)
    check("Moidoc completion at EOF", "@example" in complete_after(partial, "/// @"))
    poly = """package cars
import moilang.library.collections.list.MutableList
import moilang.library.collections.list.ArrayList
import moilang.library.collections.map.HashMap
class Car {}
func main(): int {
    let cars: MutableList<Car> = ArrayList<Car>()
    cars.add(Car())
    let ids = HashMap<int, string>((id: int) -> id)
    ids.put(1, "a")
    return cars.count()
}
"""
    check("polymorphic library analysis", not change(13, poly))
    check("specialized list interface hover", "interface MutableList<Car>" in hover_text(poly, "MutableList<Car>"))
    check("specialized map class hover", "class HashMap<int, string>" in hover_text(poly, "HashMap<int"))
    check("specialized list method", "value: Car" in hover_text(poly, "add(Car"))
    readonly = poly.replace("MutableList", "List")
    errors = change(14, readonly)
    check("read-only List rejects add", len(errors) == 1 and errors[0]["code"] == 3001
          and errors[0]["range"] == span(readonly, "add"))
    uri = other_uri
    mixed = ("package demo\nimport mois . compiler . analysis . AnalysisApi\n"
             "import builtin.runtime\nfunc main(): int { return 0 }\n")
    errors = change(138, mixed)
    check("compiler import preserves unrelated import diagnostics",
          [e["code"] for e in errors] == [4033] and errors[0]["range"] == span(mixed, "builtin.runtime"))
    retired = "func clear(): unit {}\n"
    errors = change(139, retired)
    check("reject retired unit return type", len(errors) == 1 and errors[0]["code"] == 4027
          and errors[0]["range"] == span(retired, "unit") and "void" in errors[0]["message"])
    check("replace unit with void", any(edit == {"range": span(retired, "unit"), "newText": "void"}
          for action in fixes(retired, "unit") for edit in action["edit"]["changes"][uri]))
    valid = retired.replace("unit", "void") + "class Buffer { public method reset(): void {} }\n"
    check("accept void functions and methods", not change(140, valid))
    types = complete_after(valid, "clear(): ")
    check("offer only void for empty returns", "void" in types and "unit" not in types)
    address = (Path(fixtures).parent / "library/net/address/IpAddress.moi").read_text()
    check("IP address octets and unsigned bounds", not change(141, address))
    members = complete_after(address, "octets = bytes.")
    check("ByteBuffer octets retain their element type",
          "octets" in members and members["octets"]["detail"].endswith("uint8[]"))
    broken_address = address.replace("bytes.octets()", "bytes.missingOctets()")
    errors = change(142, broken_address)
    check("unknown byte buffer method remains an error", any(e["code"] == 3001 and
          e["range"] == span(broken_address, "missingOctets") for e in errors))
    probe = """package demo
import moilang.library.core.Option
class Record { public var number: Option<int> }
func f(): void { let record = Record() }
"""
    check("optional property starts empty", not change(143, probe))
    probe = """package demo
import moilang.library.core.Result
import moilang.library.core.Success
import moilang.library.core.Failure
import moilang.library.core.Error
enum Outcome { Accepted, Rejected }
func f(result: Result<Outcome, Error>): void {
    result.ifError(() -> {})
    result.ifSuccess((s) -> {
        let code = match s { Outcome.Accepted -> 42, Outcome.Rejected -> 0 }
    })
}
"""
    if "method ifSuccess(" in (Path(fixtures).parent / "library/core/Result.moi").read_text():
        check("match enum in a successful result", not change(144, probe))
        missing = "class Required { var value: int public constructor() {} }"
        errors = change(145, missing)
        check("missing constructor write", any(e["code"] == 4055 and e["range"] == span(missing, "value") for e in errors))
        if "enum Success<T>" in (Path(fixtures).parent / "library/core/Success.moi").read_text():
            example = """import moilang.library.core.Result
import moilang.library.core.Error
func read(): int {
    let ok: Result<int, Error> = Result.Success(42)
    return match ok { Result.Success(number) -> number, Result.Failure(_) -> 0 }
}
"""
            check("generic success variant", not change(146, example))
            direct = "import moilang.library.net.address.Port\nfunc bad(): Port { return Port(42) }"
            check("private imported constructor", any(e["code"] == 4023 for e in change(147, direct)))
            wrong = example.replace("Result.Success(42)", 'Result.Success("bad")')
            check("generic variant rejects incompatible payload", any(e["code"] == 4007 for e in change(148, wrong)))
            callbacks = """import moilang.library.core.Result
import moilang.library.core.Success
import moilang.library.core.Error
func recover(result: Result<int, Error>): Result<int, Error> {
    return result.ifFailure((e) -> Success<int>(42))
}
"""
            check("generic variant callback", not change(149, callbacks))

    literals = """package demo
enum Problem { Invalid(int), Empty }
class Example {
    public method show(name: string, amount: float64, flag: bool, id: int): int { return id }
}
func main(): int {
    let e = Example()
    let problem = Problem.Invalid(12)
    return e.show("😀", -2.5, true, 2 + 3)
}
"""
    change(150, literals)
    shown = hints(literals, 'show("😀", -2.5, true, 2 + 3)')
    check("primitive hints and UTF-16 offsets", [(h["label"], h["position"]) for h in shown] ==
          [(name + ":", position(literals, value)) for name, value in [("name", '"😀"'), ("amount", "-2.5"), ("flag", "true")]])
    check("range filters argument hints", [h["label"] for h in hints(literals, "-2.5")] == ["amount:"])
    check("qualified variant hover", "Problem.Invalid(int)" in at("hover", position(literals, "Invalid(12)"))["contents"]["value"])
    check("enum hover members", "Invalid(int)" in at("hover", position(literals, "Problem {"))["contents"]["value"])

    # The same class visibility applies to every namespace, even for an
    # unused import and when the provider is opened after its consumer.
    for pkg in ("mois.compiler.tools", "sample.tools"):
        provider = (Path(root) / "src" / pkg / "Worker.moi").as_uri()
        uri = "file:///tmp/client/" + pkg + "/Consumer.moi"
        path = pkg + ".Worker"
        sample = f"package {pkg}\nimport {path}\nfunc main(): int {{ return 0 }}\n"
        notify("textDocument/didOpen", {"textDocument": {"uri": uri, "version": 1, "text": sample}})
        check("unknown owner has no namespace ban " + pkg, not read_message()["params"]["diagnostics"])
        worker = f"package {pkg}\nclass Worker {{ public method run(): int {{ return 1 }} }}\n"
        notify("textDocument/didOpen", {"textDocument": {"uri": provider, "version": 1, "text": worker}})
        read_message()
        def refreshed():
            message = read_message()["params"]
            check("refresh importer " + pkg, message["uri"] == uri)
            return message["diagnostics"]
        errors = refreshed()
        check("hidden named import " + pkg, len(errors) == 1 and errors[0]["code"] == 6009
              and errors[0]["range"] == span(sample, path))
        check("no foreign definition " + pkg, at("definition", position(sample, "Worker")) is None)
        for version, modifier in enumerate(("public ", "private ", "public ", ""), 2):
            notify("textDocument/didChange", {"textDocument": {"uri": provider, "version": version},
                "contentChanges": [{"text": worker.replace("class Worker", modifier + "class Worker")}]})
            read_message()
            errors = refreshed()
            check("access " + modifier + pkg, [e["code"] for e in errors] ==
                  ([] if modifier == "public " else [6009]))
        local = (Path(root) / "src" / pkg / "Local.moi").as_uri()
        notify("textDocument/didOpen", {"textDocument": {"uri": local, "version": 1,
            "text": sample.replace("package " + pkg, "package local").replace("return 0", "return Worker().run()")}})
        check("project-local class across packages " + pkg, not read_message()["params"]["diagnostics"])
        notify("textDocument/didChange", {"textDocument": {"uri": provider, "version": 6},
            "contentChanges": [{"text": worker.replace("class Worker", "private class Worker")}]})
        read_message()
        local_errors = read_message()["params"]
        check("private class stays in its file " + pkg, local_errors["uri"] == local and
              any(e["code"] == 6009 for e in local_errors["diagnostics"]))
        package_use = sample.replace("import " + path, "import " + pkg).replace("return 0", "return Worker().run()")
        errors = change(2, package_use)
        check("package import hides private class " + pkg, bool(errors) and
              all(e["code"] not in (4028, 6009) for e in errors) and
              "Worker" not in complete_after(package_use, "return Wor"))
        for closed in (local, uri, provider):
            notify("textDocument/didClose", {"textDocument": {"uri": closed}})
            read_message()
    uri = other_uri

# Exercise the same raw generic contract shown in the editor.
uri = "file:///tmp/Contracts.test.moi"
raw = ("package dx\nimport moilang.library.core.comparison.Comparable\n"
       "public class User : Comparable {}\n")
notify("textDocument/didOpen", {"textDocument": {"uri": uri, "version": 1, "text": raw}})
errors = read_message()["params"]["diagnostics"]
check("explain missing type and specialized method", any(
    d["code"] == 4012 and "Comparable<User>" in d["message"] and
    "compareTo(other: User): int32" in d["message"] for d in errors))
actions = fixes(raw, "Comparable {}")
check("specialize and implement, or specialize only", len(actions) == 2)
if actions:
    edits = next(a for a in actions if a["isPreferred"])["edit"]["changes"][uri]
    applied = raw.splitlines(keepends=True)
    for edit in sorted(edits, key=lambda e: e["range"]["start"]["character"], reverse=True):
        pt = edit["range"]["start"]
        line, col = pt["line"], pt["character"]
        applied[line] = applied[line][:col] + edit["newText"] + applied[line][col:]
    completed = "".join(applied).replace("// TODO: implement", "return 0")
    check("complete comparable body", not change(2, completed))

def lens_titles():
    rows = request("textDocument/codeLens", {"textDocument": {"uri": uri}})["result"]
    return [request("codeLens/resolve", row)["result"]["command"]["title"] for row in rows if "data" in row]

check("specialized implementation lens", any("Implements Comparable<User>.compareTo" in t for t in lens_titles()))
group = ("package dx\ninterface Sink<T> { method put(value: T); method flush(); method close(); }\n"
         "class Log : Sink<string> { public method put(s: string): void {} }\n")
errors = change(3, group)
check("list only missing methods", any("flush()" in d["message"] and "close()" in d["message"]
      and "put(" not in d["message"] for d in errors))
actions = fixes(group, "Log")
check("individual and bulk fixes at class", len(actions) == 3 and sum(a["isPreferred"] for a in actions) == 1)
if actions:
    edit, = next(a for a in actions if a["isPreferred"])["edit"]["changes"][uri]
    ready = group[:-2] + edit["newText"] + group[-2:]
    check("bulk fix clears contract", not change(4, ready) and not fixes(ready, "Log"))
    check("reverse implementation lens", any("1 implementation in Log" in t for t in lens_titles()))
    hits = at("implementation", position(ready, "put(value"))
    check("navigate to concrete method", len(hits) == 1 and hits[0]["range"]["start"] == position(ready, "put(s"))
wrong = group.replace("s: string", "s: int")
errors = change(5, wrong)
check("incompatible method has expected signature", any("Incompatible" in d["message"]
      and "put(value: string)" in d["message"] for d in errors))
check("never duplicate existing member", all("method put" not in e["newText"]
      for a in fixes(wrong, "Log") for e in a["edit"]["changes"][uri]))

cases = """package dx
import moilang.library.testing.TestRunner
import moilang.library.testing.TestSuite
import moilang.library.testing.assertions.Assertions
func addition(checks: Assertions): void {}
func main(): int {
    let runner = TestRunner()
    let suite = TestSuite(runner, "math")
    suite.add("add two", addition)
    runner.add("smoke", addition)
    return 0
}
"""
change(6, cases)
def play_commands():
    rows = request("textDocument/codeLens", {"textDocument": {"uri": uri}})["result"]
    return [row["command"] for row in rows if "command" in row]

plays = play_commands()
check("independent test commands and suite", [cmd["arguments"] for cmd in plays] ==
      [[uri, "math/add two"], [uri, "smoke"], [uri]] and
      all(cmd["command"] == "mois.runTest" for cmd in plays))
titles = lens_titles()
check("test suite and direct registration", any("math/add two, smoke" in t for t in titles)
      and any("2 tests" in t for t in titles))
outline = request("textDocument/documentSymbol", {"textDocument": {"uri": uri}})["result"]
check("test names in outline", any(s.get("detail") == "math/add two, smoke" for s in outline))
check("typing triggers", set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_.:@")
      <= set(caps["completionProvider"]["triggerCharacters"]))
for i, prefix in enumerate(("a", "ad", "add")):
    typing = "package dx\nfunc run(addition: int): int { return " + prefix + " }\n"
    change(7 + i, typing)
    page = at("completion", span(typing, "return " + prefix)["end"],
              context={"triggerKind": 2, "triggerCharacter": prefix[-1]})
    check("fresh completion at " + prefix, page["isIncomplete"] and any(
        item["label"] == "addition" for item in page["items"]))

def overrides(version, text, fragment):
    change(version, text)
    point = span(text, fragment)["end"]
    page = at("completion", point, context={"triggerKind": 2, "triggerCharacter": fragment[-1]})
    return {item["label"]: item for item in page["items"]}

for version, fragment in enumerate(("override", "override ", "public override method ", "override method pu"), 10):
    typing = ("package dx\ninterface Sink<T> { method put(value: T); method flush(); }\n"
              "class Log : Sink<string> {\n\tmethod flush(): void {}\n\t" + fragment + "\n}\n")
    choices = overrides(version, typing, fragment)
    check("override suggestions after " + repr(fragment), set(choices) == {"put"})
    if "put" in choices:
        item = choices["put"]
        edit = item["textEdit"]
        check("override specializes without duplicate modifiers " + str(version),
              "Sink<string>" in item["detail"] and item["insertTextFormat"] == 2
              and edit["range"]["start"] == position(typing, "override")
              and edit["range"]["end"] == span(typing, fragment)["end"]
              and edit["newText"].startswith(("" if fragment.startswith("public") else "public ") +
                  "override method put(value: string): void {\n\t\t")
              and "${0:" in edit["newText"])

choices = overrides(14, raw.replace("{}", "{\n    override\n}"), "override")
check("raw override specializes header", "compareTo" in choices and
      choices["compareTo"]["additionalTextEdits"][0]["newText"] == "<User>")
private = "package dx\ninterface Print { method print(); }\nclass Log : Print { private method print(): void {} }"
change(15, private)
actions = fixes(private, "Log")
check("visibility fix preserves existing body", len(actions) == 1 and
      actions[0]["edit"]["changes"][uri] == [{"range": span(private, "private"), "newText": "public"}])
nested = raw.replace("{}", "{ public method f(): void { override } }")
check("no overrides inside methods", "compareTo" not in overrides(16, nested, "override"))

exact = raw.replace("Comparable {}", "Comparable<User> {\n    override method compareTo\n}")
check("keep completion through the last letter", "compareTo" in overrides(17, exact, "override method compareTo"))
both = ("package dx\ninterface Sink<T> { method put(value: T); }\n"
        "interface Log { method flush(); }\nclass Output : Sink<string>, Log {\n    override\n}")
check("offer methods across interfaces", set(overrides(18, both, "override")) == {"put", "flush"})

decl = "package dx\nclass Item { public method count(): int { return 1 } }\n"
change(19, decl)
row, = request("textDocument/codeLens", {"textDocument": {"uri": uri}})["result"]
command = request("codeLens/resolve", row)["result"]["command"]
change(20, decl.replace("class Item", "class Extra {}\nclass Item"))
check("click rebinds unchanged declaration", request("workspace/executeCommand", command).get("result", False) is None)
check("stale range rejected", request("codeLens/resolve", row)["error"]["code"] == -32801)
change(21, decl.replace("Item", "Other"))
check("click rejects changed owner", request("workspace/executeCommand", command)["error"]["code"] == -32801)

provider = "file:///tmp/Channel.moi"
channel = "package dx\ninterface Channel { method receive(); }\n"
notify("textDocument/didOpen", {"textDocument": {"uri": provider, "version": 1, "text": channel}})
read_message()
client = "package dx\nclass Client : Channel {}\n"
change(22, client)
check("sibling requirement before edit", any("receive" in a["title"] for a in fixes(client, "Channel")))
notify("textDocument/didChange", {"textDocument": {"uri": provider, "version": 2},
       "contentChanges": [{"text": channel.replace("receive", "send")}]})
check("same-package contract refresh", any("send" in a["title"] for a in fixes(client, "Channel")))

age_sample = """package demo
import moilang.library.time.LocalDate
import moilang.library.core.Result
func main(): int32 {
    let now = LocalDate(2025, 2, 28)
    let birthDate = LocalDate(2000, 2, 29)
    let age = match now.minus(birthDate) {
        Result.Success(years) -> years,
        Result.Failure(_) -> -1
    }
    return age
}
"""
check("match on date subtraction", change(23, age_sample) == [])
fallible = """package demo
import moilang.library.core.Error
import moilang.library.core.Result
class Invalid : Error {
    public constructor() {}
    public method code(): int32 { return 1 }
    public method message(): string { return "invalid" }
}
class Score {
    public var value: int32
    public constructor(value: int32) {
        if value < 0 { return Invalid() }
        this.value = value
    }
}
func main(): int32 {
    let score: Result<Score, ScoreError> = Score(42)
    return match score { Result.Success(s) -> s.value, Result.Failure(_) -> 0 }
}
"""
check("inferred constructor enum", change(24, fallible) == [])
errors = change(25, fallible.replace("return Invalid()", "return 42"))
check("invalid constructor return", any(e["code"] == 4057 for e in errors))
threshold = """package demo
import moilang.library.time.LocalDate
import moilang.library.core.Error
import moilang.library.core.Result
public enum UserError : Error {
    Underage(int32)
    public method code(): int32 { return 18 }
    public method message(): string { return "underage" }
}
class User {
    birthDate: LocalDate
    public constructor(birthDate: LocalDate) {
        let now: LocalDate = LocalDate.now()!
        let eighteenYearsAgo = now.minusYears(18)!
        if (birthDate.compareTo(eighteenYearsAgo) == -1) {
            return UserError.Underage(now.minus(birthDate)!)
        }
        this.birthDate = birthDate
    }
}
"""
check("early constructor failure before assignment", change(26, threshold) == [])
errors = change(27, threshold.replace("this.birthDate = birthDate", ""))
check("missing initialization on success", any(e["code"] == 4055 for e in errors))
check("local result assertion", change(28, age_sample.replace(
    "return age", "return now.minusYears(18)!!.year()")) == [])

with tempfile.TemporaryDirectory(dir=os.path.join(root, "build")) as workspace:
    saved_path = pathlib.Path(workspace) / "User.moi"
    uri = saved_path.as_uri()
    valid = threshold.replace("now: LocalDate", "now").replace("minusYears(18)!", "minusYears(18)!!")
    valid = valid.replace("== -1", "> 0").replace("return UserError.Underage(now.minus(birthDate)!)",
        "let age = now.minus(birthDate)!\n            return UserError.Underage(age)")
    saved_path.write_text(valid)
    partial = valid.replace("birthDate.compareTo(", "birthDate.(")
    def saved_diagnostics():
        while True:
            msg = read_message()
            if msg.get("method") == "textDocument/publishDiagnostics" and msg["params"]["uri"] == uri:
                return msg["params"]["diagnostics"]
    notify("textDocument/didOpen", {"textDocument": {"uri": uri, "version": 1, "text": partial}})
    check("missing selector reported", any(e["code"] == 2001 for e in saved_diagnostics()))
    point = position(partial, "(eighteenYearsAgo)")
    notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 2},
        "contentChanges": [{"range": {"start": point, "end": point}, "text": "compareTo"}]})
    check("completed comparison clears syntax diagnostic", saved_diagnostics() == [])
    check("incomplete selector before save", any(e["code"] == 2001 for e in change(3, partial)))
    notify("textDocument/didSave", {"textDocument": {"uri": uri}})
    check("save without text reconciles disk snapshot", saved_diagnostics() == [])
    saved_path.write_text(partial)
    check("incomplete selector before full save", any(e["code"] == 2001 for e in change(4, partial)))
    notify("textDocument/didSave", {"textDocument": {"uri": uri}, "text": valid})
    check("saved text takes precedence over disk", saved_diagnostics() == [])
    for version, (expr, expected) in enumerate([
            ("now.minus(birthDate)!.", "typeOf"),
            ("now.minus(birthDate)!!.ty", "typeOf"),
            ("now.minusYears(1)!.", "compareTo"),
            ("now.minusYears(1)!!.comp", "compareTo")], 5):
        sample = valid.replace("let age = now.minus(birthDate)!", "let age = " + expr)
        change(version, sample)
        items = at("completion", span(sample, expr)["end"])["items"]
        check("completion after " + expr, expected in [item["label"] for item in items])
    notify("textDocument/didClose", {"textDocument": {"uri": uri}})

with tempfile.TemporaryDirectory(dir=os.path.join(root, "build")) as workspace:
    folder = pathlib.Path(workspace)
    (folder / "model").mkdir()
    (folder / "moislang.properties").write_text("root.package=demo\n")
    provider = """package demo.model
import moilang.library.core.Error
public class InvalidValue : Error {
    public method code(): int32 { return 1 }
    public method message(): string { return "invalid" }
}
public class Checked<T> {
    public var value: T
    public constructor(value: T, ok: bool) {
        if !ok { return InvalidValue() }
        this.value = value
    }
}
"""
    (folder / "model" / "Checked.moi").write_text(provider)
    uri = (folder / "Main.moi").as_uri()
    client = """package demo
import demo.model.Checked
func main(): int32 {
    let checked = Checked<int32>(42, true)
    if checked.isSuccess() { return 42 }
    return 1
}
"""
    notify("textDocument/didOpen", {"textDocument": {"uri": uri, "version": 1, "text": client}})
    hover = request("textDocument/hover", {"textDocument": {"uri": uri}, "position": position(client, "checked =")})
    check("imported constructor preserves generic result", "Result<Checked<int32>, CheckedError>" in
          hover.get("result", {}).get("contents", {}).get("value", ""))
    check("result member available without explicit import", change(2, client) == [])
    errors = change(3, client.replace("checked.isSuccess()", "checked.read()"))
    check("result member diagnostic", any(e["code"] == 4060 for e in errors))
    notify("textDocument/didClose", {"textDocument": {"uri": uri}})

uri = "file:///postfix-highlight.moi"
sample = """package demo
import moilang.library.time.LocalDate
func sample(): void {
    let now = LocalDate.now()!
    let past = now.minusYears(18)!!
    if now.compareTo(past) != 0 {}
}
"""
notify("textDocument/didOpen", {"textDocument": {"uri": uri, "version": 1, "text": sample}})
def semantic_highlights(uri, text):
    legend = caps["semanticTokensProvider"]["legend"]["tokenTypes"]
    tokens = request("textDocument/semanticTokens/full", {"textDocument": {"uri": uri}})["result"]["data"]
    lines = [s.encode("utf-16-le") for s in text.splitlines()]
    line = col = 0
    highlights = []
    for i in range(0, len(tokens), 5):
        delta, char, length, kind, _ = tokens[i:i + 5]
        line += delta
        col = char if delta else col + char
        piece = lines[line][2 * col:2 * (col + length)].decode("utf-16-le")
        highlights.append((line, piece, legend[kind]))
    return highlights

highlights = semantic_highlights(uri, sample)
check("postfix operators preserve member and keyword highlighting",
      [(line, piece) for line, piece, kind in highlights if kind == "operator"] ==
      [(3, "!"), (4, "!"), (4, "!"), (5, "!=")] and
      (3, "now", "variable") in highlights and (3, "now", "method") in highlights and
      (4, "let", "keyword") in highlights and (4, "minusYears", "method") in highlights and
      (5, "if", "keyword") in highlights and (5, "compareTo", "method") in highlights)
notify("textDocument/didClose", {"textDocument": {"uri": uri}})

uri = "file:///enum-highlight.moi"
sample = """package demo
import moilang.library.core.Error
public enum UserError : Error {
    AgeLowerThanEighteen(int8)
    WrongPassword

    public method code(): int32 {
        return match this {
            UserError.AgeLowerThanEighteen(_) -> 18,
            UserError.WrongPassword -> 17,
        }
    }
}
"""
notify("textDocument/didOpen", {"textDocument": {"uri": uri, "version": 1, "text": sample}})
highlights = semantic_highlights(uri, sample)
members = [(line, word) for line, word, kind in highlights if kind == "enumMember"]
payload_types = [word for _, word, kind in highlights if kind == "type"]
check("enum payload and method return types", "int8" in payload_types and "int32" in payload_types)
check("enum members with and without payload in declarations and match",
      members == [(3, "AgeLowerThanEighteen"), (4, "WrongPassword"),
                  (8, "AgeLowerThanEighteen"), (9, "WrongPassword")])
definition = request("textDocument/definition", {"textDocument": {"uri": uri},
                     "position": position(sample, "WrongPassword ->")})["result"]
check("bare enum member resolves to its declaration", bool(definition) and
      definition["range"]["start"] == position(sample, "WrongPassword"))
edited = "package demo\nenum Mode {\n    First // one\n    Second\n    Third, Last\n}\n"
change(2, edited)
check("bare variants survive edits, comments and mixed separators",
      [word for _, word, kind in semantic_highlights(uri, edited) if kind == "enumMember"] ==
      ["First", "Second", "Third", "Last"])
notify("textDocument/didClose", {"textDocument": {"uri": uri}})

main = "package demo\nfunc main(): int { let n: uint = 0; return 0 }\n"
uri = "file:///play-main.moi"
notify("textDocument/didOpen", {"textDocument": {"uri": uri, "version": 1, "text": main}})
check("main play command", play_commands() == [
    {"title": "▶ Run main", "command": "mois.runMain", "arguments": [uri]}])
types = at("completion", span(main, "uint")["end"])["items"]
check("wide unsigned completion", {"uint", "uint128", "uint256"} <= {item["label"] for item in types})
point = span(main, "uint")["end"]
check("repeat completion preserves items", at("completion", point)["items"] == types)
def outline():
    return request("textDocument/documentSymbol", {"textDocument": {"uri": uri}})["result"]
old_outline = outline()
old_hover = at("hover", position(main, "main"))
check("repeat outline and hover", old_outline and old_hover and outline() == old_outline and
      at("hover", position(main, "main")) == old_hover)
commented = main + "// café 🐳\n"
change(2, commented)
check("trailing comment positions", any("🐳" in word and kind == "comment"
      for _, word, kind in semantic_highlights(uri, commented)))
changed = main.replace("main", "work").replace("uint", "bool").replace("= 0", "= true")
change(3, changed)
check("edit invalidates position and document caches", outline() != old_outline and
      at("hover", position(main, "main")) != old_hover and
      at("completion", point)["items"] != types)

# A single pipe write supplies consecutive incremental edits. A subsequent
# request must see the final identifier, even with a split frame after it.
def edit_frame(version, changes):
    return frame_bytes(dict(jsonrpc="2.0", method="textDocument/didChange", params=dict(
        textDocument=dict(uri=uri, version=version), contentChanges=changes)))
prefix = "package demo\nclass User {}\nfunc main(): void { let user = Use"
cursor = span(prefix, "user = Use")["end"]
first = edit_frame(4, [dict(text=prefix + " }\n")])
second = edit_frame(5, [dict(range=dict(start=cursor, end=cursor), text="r()")])
next_frame = edit_frame(6, [dict(text=main)])
burst = first + second + next_frame[:12]
assert proc.stdin.write(burst) == len(burst)
current = read_message()["params"]
check("burst publishes latest identifier without waiting for partial header",
      current.get("version") == 5 and "Use'" not in str(current["diagnostics"]))
proc.stdin.write(next_frame[12:])
check("partial frame resumes", read_message()["params"]["version"] == 6)
before = edit_frame(7, [dict(text=changed)])
query = frame_bytes(dict(jsonrpc="2.0", id="outline-barrier", method="textDocument/documentSymbol",
                         params=dict(textDocument=dict(uri=uri))))
after = edit_frame(8, [dict(text=main)])
proc.stdin.write(before + query + after)
check("request observes intervening version", read_message()["params"]["version"] == 7 and
      read_message()["result"][0]["name"] == "work" and read_message()["params"]["version"] == 8)
notify("textDocument/didClose", {"textDocument": {"uri": uri}})

uri = "file:///User.test.moi"
standalone = """package demo
private func test_CreateUserShouldCreateAnUserObject() {}
private func test_second(): void {}
private func helper() {}
private func test_parameter(value: int): void {}
private func test_value(): int { return 1 }
"""
notify("textDocument/didOpen", {"textDocument": {"uri": uri, "version": 1, "text": standalone}})
check("individual private test functions without main", [x["arguments"] for x in play_commands()] ==
      [[uri, "test_CreateUserShouldCreateAnUserObject"], [uri, "test_second"]])
notify("textDocument/didClose", {"textDocument": {"uri": uri}})
shutdown = request("shutdown", None)
check("shutdown", "result" in shutdown and shutdown.get("result") is None)
notify("exit", {})
proc.stdin.close()
code = proc.wait(timeout=20)
err = proc.stderr.read().decode()
check("exit", code == 0)
if err.strip():
    print(err)
if failures:
    raise SystemExit(1)
PY
