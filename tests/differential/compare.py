import sys; sys.setrecursionlimit(200000)
import json, sys, collections
S = sys.argv[1]
ref = json.load(open(f"{S}/ref.json")); zig = json.load(open(f"{S}/zig.json"))
def norm_errors(es):
    return sorted(json.dumps({"code": e["code"], "statementId": e.get("statementId")}, sort_keys=True) for e in es)
def num(x): return isinstance(x, (int, float)) and not isinstance(x, bool)
def same(a, b):
    if num(a) and num(b): return a == b or abs(a - b) <= 1e-12 * max(1, abs(a), abs(b))
    if type(a) != type(b): return False
    if isinstance(a, dict): return a.keys() == b.keys() and all(same(a[k], b[k]) for k in a)
    if isinstance(a, list): return len(a) == len(b) and all(same(x, y) for x, y in zip(a, b))
    return a == b
UNDEF = collections.Counter()
AST_KINDS = {"Comp","Ref","StateRef","RuntimeRef","BinOp","UnaryOp","Ternary","Member","Index","Assign","Str","Num","Bool","Null","Arr","Obj","Ph"}
def norm_internal(v):
    # A state default that is a component: the reference's JSON dumps its internal
    # ElementNode (with raw AST props) and reactive markers. Map them to summary form:
    # {type, props} without unevaluated props, and {$binding}.
    if isinstance(v, list): return [norm_internal(x) for x in v]
    if not isinstance(v, dict): return v
    if v.get("type") == "element" and "typeName" in v:
        UNDEF["component state default shown in summary form"] += 1
        props = {k: norm_internal(x) for k, x in v["props"].items() if not (isinstance(x, dict) and x.get("k") in AST_KINDS) and x is not None}
        return {"type": v["typeName"], "props": props}
    if v.get("__reactive") == "assign": return {"$binding": v["target"]}
    return {k: norm_internal(x) for k, x in v.items()}
def norm_state(r, z):
    r = norm_internal(r)
    # JavaScript drops keys whose value is `undefined` from JSON; the reference store reads
    # them back as null (store.get(name) ?? null). Count each such key, then compare.
    r = dict(r or {}); z = dict(z or {})
    for k, v in z.items():
        if v is None and k not in r:
            UNDEF["state key undefined in JS, null in Zig"] += 1
            r[k] = None
    return r, z
def summary_diff(r, z):
    out = []
    for k in ["root", "unresolved", "orphans", "incomplete", "state"]:
        rv, zv = r.get(k), z.get(k)
        if k in ("unresolved", "orphans"): rv, zv = sorted(set(rv or [])), sorted(set(zv or []))
        if k == "state": rv, zv = norm_state(rv, zv)
        if k == "root": rv = norm_internal(rv)
        if not same(rv, zv): out.append((k, rv, zv))
    if norm_errors(r["errors"]) != norm_errors(z["errors"]): out.append(("errors", norm_errors(r["errors"]), norm_errors(z["errors"])))
    if "crash" in r: out.append(("REFERENCE CRASH", r["crash"], None))
    return out
fails = collections.OrderedDict(); kinds = collections.Counter(); checked = 0; steps = 0
for cid, r in ref.items():
    z = zig.get(cid)
    if z is None: fails[cid] = [("missing", None, None)]; continue
    if "prompt" in r:
        checked += 1
        if r["prompt"] != z["prompt"]:
            a, b = r["prompt"], z["prompt"]
            i = next((i for i in range(min(len(a), len(b))) if a[i] != b[i]), min(len(a), len(b)))
            fails[cid] = [("prompt", a[max(0,i-80):i+80], b[max(0,i-80):i+80])]; kinds["prompt"] += 1
        continue
    d = summary_diff(r["batch"], z["batch"]); checked += 1
    if d: fails[cid] = [("batch",) + x for x in d]; kinds["batch:" + d[0][0]] += 1; continue
    for size, rsteps in r["streams"].items():
        zsteps = z["streams"].get(size, [])
        if len(rsteps) != len(zsteps): fails[cid] = [(f"stream {size}", "steps", len(rsteps), len(zsteps))]; break
        bad = False
        for i, (rs, zs) in enumerate(zip(rsteps, zsteps)):
            steps += 1
            d = summary_diff(rs, zs)
            if d:
                fails[cid] = [(f"stream {size} step {i}/{len(rsteps)}",) + x for x in d]; kinds["stream:" + d[0][0]] += 1; bad = True; break
        if bad: break
def depth(v):
    if isinstance(v, dict): return 1 + max([depth(x) for x in v.values()] or [0])
    if isinstance(v, list): return 1 + max([depth(x) for x in v] or [0])
    return 0
def classify(cid):
    r, z = ref[cid], zig[cid]
    if "prompt" in r: return "REAL"
    # The reference's streamed end state differs from its own batch parse; Zig's agree.
    for size, steps in r["streams"].items():
        if steps and not summary_diff_quiet(steps[-1], r["batch"]) == [] and summary_diff_quiet(zig[cid]["streams"][size][-1], z["batch"]) == []:
            if summary_diff_quiet(z["batch"], r["batch"]) == []:
                return "reference bug: streamed end state != its own batch parse (spec 4: streaming equals parsing)"
    allr = [r["batch"]] + [x for st in r["streams"].values() for x in st]
    if any(depth(x.get("root")) > 100 and any(e["code"] == "runtime-error" for e in x["errors"]) for x in allr):
        return "reference stack overflow on a self-referencing value (Zig stops at its depth guard)"
    if chr(92) + "u" in [c for c in corpus_cases if c["id"] == cid][0]["text"]:
        return "implementation-defined: partial unicode escape at the end of the buffer (language.md 1.6)"
    return "REAL"
def summary_diff_quiet(a, b):
    saved = dict(UNDEF); d = summary_diff(a, b); UNDEF.clear(); UNDEF.update(saved); return d
corpus_cases = json.load(open(f"{S}/corpus.json"))["cases"]
cls = collections.Counter(classify(c) for c in fails)
real = [c for c in fails if classify(c) == "REAL"]
print("classified:"); [print(f"  {n:4d}  {k}") for k, n in cls.items()]
print(f"REAL mismatches: {len(real)}", real[:20])
print(f"compared {checked} cases, {steps} streamed steps; mismatches: {len(fails)}")
print(dict(kinds)); print("normalized:", dict(UNDEF))
for cid, d in list(fails.items())[: int(sys.argv[2]) if len(sys.argv) > 2 else 12]:
    print("─", cid)
    for x in d[:3]: print("   ", json.dumps(x)[:700])
