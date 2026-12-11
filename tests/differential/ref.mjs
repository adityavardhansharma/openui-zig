// Differential reference: runs @openuidev/lang-core on a corpus and prints canonical
// summaries (the conformance runner's summarize/evaluateResult), batch and streamed.
import fs from "node:fs";
import * as z from "zod/v4";
import {
  createLibrary, createParser, createStore, createStreamingParser, defineComponent,
  evaluate, evaluateRoot, generateSystemPrompt, markReactive,
} from "@openuidev/lang-core";

const [, , corpusPath, outPath] = process.argv;
const corpus = JSON.parse(fs.readFileSync(corpusPath, "utf8"));
const out = {};

function makeLibrary(spec) {
  const lib = {
    ...createLibrary({
      components: Object.entries(spec.components).map(([name, { signature, description }]) => {
        const bindable = new Set([...signature.matchAll(/(\w+)\??: \$binding</g)].map((m) => m[1]));
        const props = Object.keys(spec.schema.$defs[name]?.properties ?? {}).map((key) => {
          const s = z.any();
          if (bindable.has(key)) markReactive(s);
          return [key, s];
        });
        return defineComponent({ name, description, props: z.object(Object.fromEntries(props)), component: null });
      }),
      root: spec.root,
    }),
    toJSONSchema: () => spec.schema,
  };
  const functions = Object.fromEntries(Object.entries(spec.schema.functions ?? {})
    .filter(([name]) => name === "Upper")
    .map(([name, f]) => [name, { ...f, fn: ({ text }) => String(text ?? "").toUpperCase() }]));
  const actionParams = Object.fromEntries(Object.entries(spec.schema.actions ?? {})
    .map(([name, a]) => [name, Object.keys(a.params.properties ?? {})]));
  return { lib, functions, actionParams };
}

function summarizeAction(s, ev, ap) {
  switch (s.type) {
    case "continue_conversation": return { action: "ToAssistant", args: s.context == null ? [s.message] : [s.message, s.context] };
    case "open_url": return { action: "OpenUrl", args: [s.url] };
    case "set": return { action: "Set", args: [s.target, ev(s.valueAST) ?? null] };
    case "reset": return { action: "Reset", args: s.targets };
    case "run": return { action: "Run", args: [s.statementId] };
    default: {
      const params = s.params ?? {};
      const keys = ap[s.name] ?? Object.keys(params);
      return { action: s.name, args: keys.map((k) => summarize(params[k], ev, ap)) };
    }
  }
}
function summarize(v, ev, ap) {
  if (v == null || typeof v !== "object") return v ?? null;
  if (Array.isArray(v)) return v.map((x) => summarize(x, ev, ap));
  if (v.type === "element") {
    const props = Object.entries(v.props).map(([k, pv]) => [k, summarize(pv, ev, ap)]).filter(([, s]) => s !== null);
    return { type: v.typeName, props: Object.fromEntries(props) };
  }
  if (Array.isArray(v.steps)) return { actions: v.steps.map((s) => summarizeAction(s, ev, ap)) };
  if (v.__reactive === "assign") return { $binding: v.target };
  return Object.fromEntries(Object.entries(v).map(([k, pv]) => [k, summarize(pv, ev, ap)]));
}
function evaluateResult(result, L, spec) {
  const store = createStore();
  store.initialize(result.stateDeclarations ?? {}, {});
  const ctx = {
    getState: (name) => store.get(name) ?? null,
    resolveRef: (name) => {
      const q = result.queryStatements.find((s) => s.statementId === name);
      if (q) return q.defaultsAST ? evaluate(q.defaultsAST, ctx) : null;
      const m = result.mutationStatements.some((s) => s.statementId === name);
      return m ? { status: "idle", data: null, error: null } : null;
    },
    functions: L.functions,
    actions: spec.schema.actions,
  };
  const runtimeErrors = [];
  let tree = null, crash = null;
  try { tree = evaluateRoot(result, { ctx, library: L.lib, store, errors: runtimeErrors }); }
  catch (e) { crash = String(e && e.message || e); }
  const errs = [...result.meta.errors.map((e) => ({ code: e.code, statementId: e.statementId ?? null })),
                ...runtimeErrors.map((e) => ({ code: e.code, statementId: e.statementId ?? null }))];
  let root;
  try { root = JSON.parse(JSON.stringify(summarize(tree, (ast) => evaluate(ast, ctx), L.actionParams) ?? null)); }
  catch (e) { crash = String(e && e.message || e); root = null; }
  return { root, errors: errs, unresolved: [...new Set(result.meta.unresolved)].sort(), orphans: [...new Set(result.meta.orphaned)].sort(),
           incomplete: result.meta.incomplete, state: JSON.parse(JSON.stringify(result.stateDeclarations ?? {})), ...(crash ? { crash } : {}) };
}

const specs = {}, libs = {};
for (const [name, path] of Object.entries(corpus.libraries)) {
  specs[name] = JSON.parse(fs.readFileSync(path, "utf8"));
  libs[name] = makeLibrary(specs[name]);
}
for (const c of corpus.cases) {
  const spec = specs[c.library], L = libs[c.library];
  if (c.kind === "prompt") { out[c.id] = { prompt: generateSystemPrompt({ library: spec, promptOptions: c.options }) }; continue; }
  const r = { batch: evaluateResult(createParser(spec.schema, spec.root).parse(c.text), L, spec), streams: {} };
  for (const size of c.chunkSizes ?? []) {
    const p = createStreamingParser(spec.schema, spec.root);
    const steps = [];
    for (let i = 0; i < c.text.length; i += size) {
      const end = Math.min(c.text.length, i + size);
      const last = end === c.text.length;
      p.push(c.text.slice(i, end), last);
      steps.push(evaluateResult(p.getResult(last), L, spec));
    }
    r.streams[size] = steps;
  }
  out[c.id] = r;
}
fs.writeFileSync(outPath, JSON.stringify(out));
console.log(`reference: ${corpus.cases.length} cases`);
