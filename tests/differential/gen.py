import json, os, random, glob, sys
REPO = "/media/data106/Projects/OpenZigUI"
rng = random.Random(int(sys.argv[2]) if len(sys.argv) > 2 else 1)
N = int(sys.argv[1]) if len(sys.argv) > 1 else 1500
cases = []
SIZES = [1, 3, 7, 23]

# 1. Every fixture program.
for f in sorted(glob.glob(f"{REPO}/spec/fixtures/1.0/*/*/input.oui")):
    cases.append({"id": "fixture:" + f.split("1.0/")[1], "library": "fixtures", "kind": "program", "text": open(f).read(), "chunkSizes": SIZES})
for f in sorted(glob.glob(f"{REPO}/spec/fixtures/1.0/*/*/chunks.json")):
    cases.append({"id": "fixture:" + f.split("1.0/")[1], "library": "fixtures", "kind": "program", "text": "".join(json.load(open(f))), "chunkSizes": SIZES})

# 2. Hand-written edge cases.
EDGE = [
 'root = Stack([Text("a\\u00e9\\n\\t\\"q\\""), Text(\'it\\\'s\')])',
 'root = Stack([Text("unterminated',
 'root = Stack([Text("x"), Text(1 + 2 * 3)])\n// trailing comment',
 'root = Stack([t])\nt = $c ? Text("yes")\n  : Text("no")\n$c = true',
 'root = Stack([a])\na = Stack([b])\nb = Stack([a])',
 'root = Stack([Text(@Count([1,2,3]) + "")]) ; junk @@ ##',
 '```openui\nroot = Stack([Text("fenced")])\n```\nprose after',
 'Some prose first\n```\nroot = Stack([Text("x")])',
 'root = Stack([Table([Col("n", [1 - 2, -3, 4 -5, (1+2)*-3, 10 % 3, 7 / 0, "3" * "4"])])])',
 'root = Stack([Table([Col("cmp", [1 < 2, "10" > "9", null == 0, "" == 0, "a" != "b", !"", !!0, 0 || "z", 1 && 2])])])',
 'root = Stack([Table([Col("m", [o.a.b, o.c[1], arr.k, arr.length, arr[5], "str".length])])])\no = {a: {b: 1}, c: [10, 20]}\narr = [{k: 1}, {k: 2}, {}]',
 'root = Stack([Table([Col("s", @Sort([{n: "b"}, {n: "A"}, {n: "a"}, {n: 10}, {n: "9"}], "n")), Col("f", @Filter([1, 2, 3, 4], "", ">", 2)), Col("r", @Round([1.005, 2.5, -2.5], 2))])])',
 'root = Stack([Table([Col("agg", [@Sum([1, "2", true, null]), @Avg([]), @Min([5, 3]), @Max(["7", 2]), @First([]), @Last([1, 2])])])])',
 'root = Stack(@Each([{t: "a"}, {t: "b"}], "it", Text(it.t)))',
 'root = Stack([Button("Go", Action([@Set($x, $x + 1), @Reset($y), @ToAssistant("hi", {a: 1})]))])\n$x = 1\n$y = "q"',
 'root = Stack([Button("Share", null, null, @CopyToClipboard("t")), Button("Bad", @CopyToClipboard(3)), Button("Url", @OpenUrl("https://x"))])',
 'root = Stack([Form("f", [Input("e", "Email", $email, {required: true, email: true}), Select("s", [SelectItem("a", "A")], $sel)])])',
 'q = Query("t", {a: $v}, {rows: [1, 2]})\nm = Mutation("u", {b: 1})\nroot = Stack([Metric("n", @Count(q.rows)), Text(m.status), Button("Do", @Run(m))])\n$v = 3',
 'root = Stack([Text(Query("t", {}, {})), Query("t", {}, {}), Mutation("m", {})])',
 'root = Stack([Unknown(1), Text(), Text(null), Text("a", "body", "x"), Tag("t", "blue"), Card(Text("bare"))])',
 'root = Stack([Metric("x", "notanumber"), Metric("y"), Text(5), Stack("notalist")])',
 'page = Stack([Text("fallback")])',
 'root = "string root"',
 'root = $missing',
 'root = Stack([Text(@Upper("abc")), Text(@Upper()), Text(@Upper(1, 2)), Text(@Nope(1))])',
 '$a = 1\n$b = $a + 1\n$c = [$a, {x: $b}]\n$d = @Count([1,2])\nroot = Stack([Text($b + "")])',
 'root = Stack([a, a])\na = Text("shared")',
 'root = Stack([t])\nt = Text("one")\nt = Text("two")\nt = Text("thr',
 'root = Stack([Text("a")])\n\n\n   \nx = Text("orphan")\n$s = 1',
 'root = Card("T", [Text("x"), "data", 5, {o: 1}, [1], null, missing])',
 'root = Stack([Text("#notcomment"), Text(\'// not either\')]) # comment',
 'root = Stack([Text($t)])\n$t = "x" + 1 + null + true',
 'root = Stack([Text(1.5e3 + ""), Text(1e21 + ""), Text(0.1 + 0.2 + ""), Text(-0 + ""), Text(1/3 + "")])',
 'root = Stack([Text({a: 1} + ""), Text([1, [2, 3]] + ""), Text(null + "x")])',
 'root=Stack([Text("no spaces"),Text("x"),])',
 'root = Stack([\n  Text("multi"),\n  Text("line")\n])',
 'root = Stack([Text(a ? "t" : b ? "u" : "v")])\na = false\nb = 0',
 'root = Stack([Input("q", "p", $q), Input("r", $q2)])',
 'root = Stack([Table([Col("i", [m[0], m["0"], m[-1], m[1.5], m[null]])])])\nm = [9, 8]',
 'root = Stack([Text(x.y.z)])\nx = {y: null}',
 'root = Stack([Button("A", [@Set($s, 1), @ToAssistant("b")])])',
 'root = Stack([Button("A", $c ? @ToAssistant("x") : @OpenUrl("y"))])\n$c = false',
 'root = Stack([Select("s", [SelectItem("v", "L"), Text("bad")], $v)])',
 'root = Stack([Text("\\uD83D\\uDE00 emoji"), Text("bad \\x escape")])',
 'root = Stack([Text("tab\there")])',
 '   \n\n',
 '',
 'not a program at all',
 'root = Stack([Table([Col("each", @Each([1, 2, 3], "n", n * n))])])',
 'root = Stack(@Each(rows, "r", Button(r.name, @Set($sel, r.id))))\nrows = [{name: "A", id: 1}, {name: "B", id: 2}]',
 'root = Stack([Text(@Sort("notarray", "x") + "")])',
 '$x = Query("t", {}, {a: 1})\nroot = Stack([Text($x.a + "")])',
 'root = Stack([Text(q1.v + "")])\nq1 = Query("a", {x: q2.v}, {v: 1})\nq2 = Query("b", {x: q1.v}, {v: 2})',
 'root = Stack([Text("x")])\nroot = Text("redefined")',
 'Root = Stack([])\nroot = Stack([Text("lower")])',
 'root = Stack([Text("a" "b")])',
 'root = Stack([Text((1, 2))])',
 'root = Stack([Text(-"5" + ""), Text(+5)])',
 'root = Stack([Text($v = 3)])',
 'root = Stack([Text("x")]\n',
 'root = Stack([Text("a"), Text("b"),\n  Text("c")])\nextra = 1',
]
for i, t in enumerate(EDGE):
    cases.append({"id": f"edge:{i}", "library": "fixtures", "kind": "program", "text": t, "chunkSizes": SIZES})

# 3. Random programs over the fixture library.
COMPS = ["Stack", "Card", "Text", "Tag", "Metric", "Button", "Form", "Input", "Select", "SelectItem", "Table", "Col", "Nope"]
def s():
    return rng.choice(['"a"', '"Hello"', '"x y"', '""', "'q'", '"e\\"s"', '"heading"', '"body"', '"green"', '"row"', '"column"'])
def lit():
    return rng.choice([s(), str(rng.randint(-5, 50)), "1.5", "true", "false", "null", "[]", "{}", "[1, 2]", '{k: "v"}'])
def expr(d, names, states):
    if d <= 0: return rng.choice([lit(), rng.choice(names) if names else lit(), rng.choice(states)])
    r = rng.random()
    if r < 0.25: return lit()
    if r < 0.35: return rng.choice(names) if names else lit()
    if r < 0.42: return rng.choice(states)
    if r < 0.55: return f"{expr(d-1, names, states)} {rng.choice(['+','-','*','/','%','==','!=','<','>','<=','>=','&&','||'])} {expr(d-1, names, states)}"
    if r < 0.62: return f"{expr(d-1, names, states)} ? {expr(d-1, names, states)} : {expr(d-1, names, states)}"
    if r < 0.67: return f"!{expr(d-1, names, states)}" if rng.random() < .5 else f"-{expr(d-1, names, states)}"
    if r < 0.72: return f"({expr(d-1, names, states)}).{rng.choice(['a','length','0','k'])}"
    if r < 0.76: return f"{expr(d-1, names, states)}[{rng.choice(['0','1','\"k\"'])}]"
    if r < 0.86:
        fn = rng.choice(["@Count", "@Sum", "@First", "@Max", "@Round", "@Upper", "@Sort", "@Filter", "@Each", "@Nope", "@Abs"])
        if fn == "@Each": return f'@Each([1, 2], "i", {comp(d-1, names, states)})'
        if fn == "@Filter": return f'@Filter([{{v: 1}}, {{v: 2}}], "v", ">", {expr(d-1, names, states)})'
        if fn == "@Sort": return f'@Sort([3, "1", "b", "A"], "", {rng.choice(["\"desc\"", "\"asc\"", "null"])})'
        return f"{fn}({expr(d-1, names, states)})"
    if r < 0.93: return "[" + ", ".join(expr(d-1, names, states) for _ in range(rng.randint(0, 3))) + "]"
    return comp(d-1, names, states)
def action(d, names, states):
    steps = [rng.choice([f'@ToAssistant({s()})', f'@Set({rng.choice(states)}, {expr(1, names, states)})', f'@Reset({rng.choice(states)})', '@OpenUrl("https://x.y")', f'@Run({rng.choice(names) if names else "q"})', f'@CopyToClipboard({lit()})']) for _ in range(rng.randint(1, 3))]
    return steps[0] if len(steps) == 1 and rng.random() < .5 else "Action([" + ", ".join(steps) + "])"
def comp(d, names, states):
    c = rng.choice(COMPS)
    n = rng.randint(0, 4)
    args = []
    for k in range(n):
        if c in ("Stack", "Card", "Form") and k == (1 if c != "Stack" else 0):
            args.append("[" + ", ".join(rng.choice([comp(d-1, names, states) if d > 0 else lit(), rng.choice(names) if names else lit(), "null", lit()]) for _ in range(rng.randint(0, 3))) + "]")
        elif c == "Button" and k == 1:
            args.append(action(d, names, states))
        else:
            args.append(expr(max(d-1, 0), names, states))
    sep = rng.choice([", ", ",", " , ", " "])
    return f"{c}(" + sep.join(args) + ")"
for i in range(N):
    names = [f"n{j}" for j in range(rng.randint(1, 6))]
    states = [f"$s{j}" for j in range(rng.randint(1, 3))]
    lines = []
    if rng.random() < 0.9: lines.append(f"root = Stack([{', '.join(rng.sample(names, rng.randint(1, len(names))))}])")
    for nm in names:
        if rng.random() < 0.08: continue  # unresolved
        r = rng.random()
        if r < 0.1: lines.append(f'{nm} = Query("{rng.choice(["t","u"])}", {{a: {rng.choice(states)}}}, {{rows: [1, 2], v: {lit()}}})')
        elif r < 0.15: lines.append(f'{nm} = Mutation("m", {{x: {rng.choice(states)}}})')
        else: lines.append(f"{nm} = {comp(3, names, states) if rng.random() < .7 else expr(3, names, states)}")
    for st in states:
        if rng.random() < 0.6: lines.append(f"{st} = {lit() if rng.random() < .7 else expr(2, [], states)}")
    if rng.random() < 0.2: lines.append(f"{rng.choice(names)} = {comp(2, names, states)}")  # duplicate
    rng.shuffle(lines) if rng.random() < 0.3 else None
    text = "\n".join(lines)
    if rng.random() < 0.1: text = "Here:\n```openui\n" + text + ("\n```\nDone." if rng.random() < .5 else "")
    if rng.random() < 0.1: text = text + " // c"
    if rng.random() < 0.1: text = text[: rng.randint(0, len(text))]  # truncated
    cases.append({"id": f"fuzz:{i}", "library": "fixtures", "kind": "program", "text": text, "chunkSizes": [1, rng.randint(2, 40)]})

# 4. Intelligent UI programs (no library functions other than Upper).
for f in sorted(glob.glob(f"{REPO}/examples/programs/*.oui")):
    cases.append({"id": "iui:" + os.path.basename(f), "library": "intelligent", "kind": "program", "text": open(f).read(), "chunkSizes": SIZES})

# 5. Prompts.
OPTS = [{}, {"bindings": True}, {"toolCalls": True}, {"builtinFunctions": True}, {"editMode": True}, {"inlineMode": True},
        {"tools": ["listTickets", {"name": "createTicket", "description": "Create one", "inputSchema": {"type": "object", "properties": {"title": {"type": "string"}, "p": {"type": "string", "enum": ["low", "high"]}, "n": {"type": "integer"}, "tags": {"type": "array", "items": {"type": "string"}}, "o": {"type": "object", "properties": {"x": {"type": "boolean"}}}}, "required": ["title"]}, "outputSchema": {"type": "object", "properties": {"id": {"type": "number"}, "tags": {"type": "array"}, "ok": {"type": "boolean"}, "s": {"type": "string"}, "nested": {"type": "object", "properties": {"z": {"type": "number"}}}}}}]},
        {"preamble": "Custom preamble.", "examples": ["root = Stack([])", "ex2"], "toolExamples": ["tx"], "additionalRules": ["Rule one.", "Rule two."], "editMode": True, "inlineMode": True, "toolCalls": True},
        {"toolCalls": True, "bindings": False}, {"bindings": True, "builtinFunctions": False}]
for lib in ["fixtures", "intelligent", "grouped"]:
    for i, o in enumerate(OPTS):
        cases.append({"id": f"prompt:{lib}:{i}", "library": lib, "kind": "prompt", "options": o})

# A library with component groups and notes, derived from the fixtures library.
g = json.load(open(f"{REPO}/spec/fixtures/1.0/library.json"))
g["componentGroups"] = [{"name": "Layout", "components": ["Stack", "Card", "Nope"], "notes": ["Use Stack for columns."]}, {"name": "Text", "components": ["Text", "Tag", "Text"]}]
json.dump(g, open(os.path.join(os.path.dirname(__file__), "grouped.json"), "w"))

corpus = {"libraries": {"fixtures": f"{REPO}/spec/fixtures/1.0/library.json", "intelligent": f"{REPO}/libraries/intelligent-ui/library.json", "grouped": os.path.join(os.path.dirname(os.path.abspath(__file__)), "grouped.json")}, "cases": cases}
json.dump(corpus, open(os.path.join(os.path.dirname(__file__), "corpus.json"), "w"))
print(len(cases), "cases")
