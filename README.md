# OpenZigUI

**OpenUI Lang for Zig.** A spec-conformant, streaming [OpenUI](https://www.openui.com) renderer
written in Zig: it reads OpenUI Lang while a model is still writing it and draws native UI,
on the desktop and in the terminal.

[![CI](https://github.com/adityavardhansharma/openui-zig/actions/workflows/ci.yml/badge.svg)](https://github.com/adityavardhansharma/openui-zig/actions/workflows/ci.yml)

| | |
| --- | --- |
| **Spec** | OpenUI Lang 1.0: **59/59** program conformance cases and **12/12** interaction cases pass (`zig build conformance`) |
| **Streaming** | A valid page after every chunk; streamed result equals a batch parse, byte for byte |
| **Core dependencies** | None. The parser, runtime, and prompt generator use only the Zig standard library |
| **Surfaces** | Native desktop (dvui) and terminal (pure Zig std) |
| **Zig** | 0.17.1 |

```
root = Col([header, chart])                       ┌──────────────────────────────┐
header = Title("Lisbon this week", "xl")    ───▶  │ Lisbon this week             │
chart = Chart("area", days, "day", ["temp"])      │  ▁▂▃▅▆█▇  temp               │
days = [{day: "Mon", temp: 21}, ...]              └──────────────────────────────┘
```

---

## Contents

- [What it is](#what-it-is)
- [Quick start](#quick-start)
- [Use it in your Zig app](#use-it-in-your-zig-app)
  - [Load a library](#1-load-a-library)
  - [Stream a response](#2-stream-a-response)
  - [Draw the tree](#3-draw-the-tree)
  - [Clicks, typing, and events](#4-clicks-typing-and-events)
  - [Tools: Query and Mutation](#5-tools-query-and-mutation)
  - [Errors for the model](#6-errors-for-the-model)
  - [The system prompt](#7-the-system-prompt)
  - [Edit mode, stored messages, serialization](#8-edit-mode-stored-messages-and-serialization)
  - [Library functions](#9-library-functions)
- [Command-line tools](#command-line-tools)
- [Spec coverage](#spec-coverage)
- [How streaming stays smooth](#how-streaming-stays-smooth)
- [Architecture](#architecture)
- [License](#license)

---

## What it is

An OpenUI renderer reads OpenUI Lang, the compact language a model writes to describe a UI,
and turns it into interface while the answer streams in. OpenZigUI is one Zig renderer with
two drawing surfaces:

| Layer | What it does | Depends on | Runs on |
| --- | --- | --- | --- |
| **`openui`** (core) | Streaming parser, evaluator, state, forms, actions, queries and mutations, edit merging, message protocol, prompt generation | Zig std only | Anything Zig targets |
| **`openui-ui`** | Shared by every surface: defensive prop access, themes and CSS colors, chart model, keyed animation, Markdown, icons | Zig std only | Anything Zig targets |
| **`openui-dvui`** | Native desktop window | [dvui](https://github.com/david-vanderson/dvui) on the Zig `wio` backend; C only for font rasterization | Linux, macOS, Windows |
| **`openui-tui`** | Terminal UI with braille charts and interactive forms | Zig std only, no C | Any ANSI terminal, over SSH too |

Because the core has no dependencies, the same code also builds for WebAssembly, for servers
(validate model output, generate prompts), or as a library other languages call. Every
surface draws the same evaluated tree, so streaming, state, and spec behavior are identical
everywhere; a new surface is a drawing layer, not a new renderer.

The renderers implement the official **Intelligent UI** component library
([libraries/intelligent-ui](libraries/intelligent-ui)), the same LibrarySpec the official
React, SwiftUI, and Compose clients use. A prompt or a stored conversation made for those
clients renders here unchanged.

## Quick start

Requires [Zig 0.17.1](https://ziglang.org/download/).

```bash
git clone https://github.com/adityavardhansharma/openui-zig
```

```bash
cd openui-zig && zig build conformance
```

```bash
zig build test
```

```bash
zig build run-core
```

`zig build conformance` runs the official OpenUI 1.0 fixtures (vendored in
[spec/fixtures/1.0](spec/fixtures/1.0)) and prints a pass/fail line per case. `run-core` runs
[examples/core.zig](examples/core.zig), the whole core API in one file.

## Use it in your Zig app

Add the package:

```bash
zig fetch --save git+https://github.com/adityavardhansharma/openui-zig
```

Then import the module in `build.zig`:

```zig
const openui_dep = b.dependency("openui", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("openui", openui_dep.module("openui"));
```

The snippets below come from [examples/core.zig](examples/core.zig), which CI builds and runs.

### 1. Load a library

A library is a LibrarySpec: the JSON document that lists your components, their positional
props (the key order of `properties`), and their signatures (prompt.md, section 2).
[libraries/intelligent-ui/library.json](libraries/intelligent-ui/library.json) is a complete
one.

```zig
var lib = try openui.library.Library.fromSpecJson(gpa, spec_json);
defer lib.deinit();
```

### 2. Stream a response

Create one `Runtime` per assistant message. Push chunks as they arrive and call `finish`
when the stream ends. After every chunk, `tree()` is a valid page: completed statements are
parsed once, the pending one is closed implicitly, and unresolved references are simply
left out.

```zig
var rt: openui.runtime.Runtime = .init(gpa, &lib, .{
    .tools = .{ .call = Tools.call },
    .on_action = .{ .call = onAction },
});
defer rt.deinit();

while (try nextChunk()) |chunk| {
    try rt.push(chunk);
    try draw(try rt.tree());
}
try rt.finish(); // queries run, actions start working
```

`push` accepts plain OpenUI Lang, prose with fenced programs, and stored messages with
`]]>openui:` marker lines. `update(text, streaming)` sets the whole text instead; text
that extends the previous text is parsed incrementally.

To keep the reveal smooth when chunks arrive in bursts, feed the parser through
`openui.pacer.Pacer`: it releases text at a steady rate and catches up within a fixed
window, so the page never jumps.

### 3. Draw the tree

`tree()` returns the evaluated root `Element`: a type name and named props, in schema order.
Props are plain values (strings, numbers, booleans, arrays, objects), child elements, action
plans (`.plan`), or two-way bindings (`.binding`).

```zig
const root = (try rt.tree()) orelse return; // null: nothing renders yet
for (root.prop("children").?.array) |child| {
    const e = child.element;
    if (std.mem.eql(u8, e.type_name, "Metric"))
        std.debug.print("{s}: {d}\n", .{ e.prop("label").?.string, e.prop("value").?.number });
}
```

`openui-ui` adds defensive accessors for half-streamed props (`props.stringOr`,
`props.choice`, `props.children`) and a stable `props.key` per element, so widget and
animation state survive re-parses.

### 4. Clicks, typing, and events

A component's action prop is an `ActionPlan`. Run it on click; the runtime executes the steps
in order (`@Set`, `@Reset`, `@Run` awaiting mutations, `@ToAssistant`, `@OpenUrl`, custom
actions) and stops after a failed mutation.

```zig
try rt.triggerAction(label, form_name, e.prop("action") orelse .null);
```

Typing writes either through a binding (a `$variable` passed to a bindable prop) or into a
form field:

```zig
switch (e.prop("value") orelse .null) {
    .binding => |b| try rt.setBinding(b, .{ .string = text }),
    else => try rt.setField(form_name, "input", field_name, .{ .string = text }),
}
```

Events reach the host in the shape of language.md section 6.3:

```zig
fn onAction(_: ?*anyopaque, event: *const openui.runtime.ActionEvent) void {
    // event.type: "continue_conversation", "open_url", or a custom action name
    // event.human_friendly_message, event.params, event.form_name, event.form_state
}
```

### 5. Tools: Query and Mutation

`Query("tool", args, defaults)` and `Mutation("tool", args)` call your tools. The runtime
hands you a request; answer it now or later, from any event loop. Queries re-run when the
`$variables` in their arguments change, wait for the queries they read, and discard results
for stale arguments.

```zig
const Tools = struct {
    fn call(_: ?*anyopaque, rt: *openui.runtime.Runtime, req: openui.runtime.ToolRequest) void {
        // req.tool, req.args (a Value). Copy what you need, answer when ready:
        rt.completeTool(req.id, .{ .ok = result }) catch {};
        // or .{ .not_found = &.{"orders"} }, .{ .failed = "timeout" }, .{ .mcp_error = msg }
    }
};
```

Call `rt.tick(now_ns)` from your loop to drive `Query(..., refreshSeconds)` timers.

### 6. Errors for the model

Mistakes remove the smallest unit (a prop, a component, a statement) and everything else
renders. `pollErrors` gives the error list in the wire shape of section 8.3 when it changes,
ready to send back to the model; it is held back while streaming and reports an empty list
on recovery.

```zig
if (try rt.pollErrors(arena)) |errs| {
    for (errs) |e| try e.writeJson(writer); // {"source":"parser","code":"missing-required",...}
}
```

### 7. The system prompt

`prompt.generate` writes the system prompt that teaches a model your library, the same bytes
the official `generateSystemPrompt` produces for the same inputs (prompt.md, section 4).

```zig
const system = try openui.prompt.generate(arena, &lib, .{
    .tools = &.{.{ .name = "orders" }}, // teaches Query, Mutation and @Run
    .inline_mode = true,                // prose plus fenced code
});
```

### 8. Edit mode, stored messages, and serialization

```zig
// Merge a model's patch into the current program (language.md, section 7).
const merged = try openui.merge.merge(arena, current_program, patch, "root");

// Read and write stored messages with ]]>openui: markers (prompt.md, section 7).
const msg = try openui.message.parse(arena, stored_text, false);

// Serialize a rendered tree back to OpenUI Lang (language.md, section 9).
const source = try openui.serialize.serialize(arena, &lib, tree, rt.result.state);
```

### 9. Library functions

A LibrarySpec can declare pure functions (`@Percent(done, total)`). Register the Zig
implementation:

```zig
try lib.setFunction("Upper", .{ .call = struct {
    fn upper(_: ?*anyopaque, arena: std.mem.Allocator, args: []const openui.value.Field) anyerror!openui.value.Value {
        const text = args[0].value.string;
        return .{ .string = try std.ascii.allocUpperString(arena, text) };
    }
}.upper });
```

Arguments arrive validated against the function's params; an error you return is reported as
`runtime-error` and the call evaluates to null.

## Command-line tools

`zig build` installs these to `zig-out/bin`:

| Tool | What it does |
| --- | --- |
| `openui-conformance` | Runs the conformance fixtures (`zig build conformance`, `-Dfixtures=<dir>` for another copy) |
| `openui-check <library.json> <program.oui> [--stream N]` | Prints the rendered tree, errors, unresolved names, and orphans; `--stream N` shows the tree after every N-byte chunk |
| `openui-prompt <library.json> [--tools] [--bindings] [--edit] [--inline]` | Prints the system prompt for a library |

## Spec coverage

| Spec section | Where |
| --- | --- |
| 1.2 Source text: fences, comments | [src/source.zig](src/source.zig) |
| 1.3 Lexical elements | [src/lexer.zig](src/lexer.zig) |
| 1.4 Statements, multi-line ternaries | [src/statements.zig](src/statements.zig) |
| 1.5, 1.6 Expressions and grammar | [src/expr.zig](src/expr.zig), [src/ast.zig](src/ast.zig) |
| 2 Program model: kinds, entry, references, duplicates | [src/parser.zig](src/parser.zig), [src/materialize.zig](src/materialize.zig) |
| 3.1 to 3.3 Values, coercion, operators, member access | [src/eval.zig](src/eval.zig), [src/value.zig](src/value.zig), [src/ecma.zig](src/ecma.zig) |
| 3.4, 3.5 Built-ins, `@Each`, locale `@Sort` | [src/eval.zig](src/eval.zig), [src/collate.zig](src/collate.zig) |
| 3.6 Custom functions | [src/eval.zig](src/eval.zig), [src/library.zig](src/library.zig) |
| 4 Streaming | [src/parser.zig](src/parser.zig) (`StreamParser`), [src/pacer.zig](src/pacer.zig) |
| 5 State, bindings, forms, validation rules | [src/store.zig](src/store.zig), [src/runtime.zig](src/runtime.zig), [src/rules.zig](src/rules.zig), [src/regex.zig](src/regex.zig) |
| 6 Queries, mutations, actions, tools | [src/runtime.zig](src/runtime.zig) |
| 7 Incremental editing | [src/merge.zig](src/merge.zig) |
| 8 Errors and recovery | [src/schema.zig](src/schema.zig), [src/errors.zig](src/errors.zig), `Runtime.pollErrors` |
| 9 Tree and serialization | [src/serialize.zig](src/serialize.zig), [src/summary.zig](src/summary.zig) |
| prompt.md 2 LibrarySpec | [src/library.zig](src/library.zig) |
| prompt.md 4 Prompt generation | [src/prompt.zig](src/prompt.zig) |
| prompt.md 7 Message protocol | [src/message.zig](src/message.zig) |

The spec says clients in other languages must reproduce ECMAScript number formatting,
string-to-number parsing, loose equality, and `localeCompare`. OpenZigUI does all four in
Zig ([src/ecma.zig](src/ecma.zig), [src/collate.zig](src/collate.zig)), plus the regular
expressions the `pattern` rule needs ([src/regex.zig](src/regex.zig)), with no C.

## How streaming stays smooth

Parsing correctly is half of streaming; the other half is how the page feels while it grows.

1. **Every chunk is a valid page.** Completed statements are parsed once and cached; only the
   pending tail is re-parsed after implicit closing. A late fence resets the cache.
2. **Steady reveal.** `Pacer` turns bursty network chunks into an even flow of text, scheduling
   each backlog to drain within a catch-up window.
3. **Stable identity.** Elements are keyed by statement name (or tree path), so focus,
   cursors, open dropdowns, and animation state survive each re-parse.
4. **Motion, not popping.** `Motion` glides chart bars and numbers to new values and eases in
   new components; nothing already on screen jumps.
5. **State is never clobbered.** A default read from a half-written statement is replaced
   when the full one arrives, unless the user already typed.

## Architecture

```
            bytes ──▶ message markers ──▶ fences & comments ──▶ statements ──▶ expressions
                                                                     │ completed: parsed once
                                                                     ▼
LibrarySpec ──▶ materialize (refs, validation, recovery) ──▶ ParseResult ──▶ Runtime
                                                                   state · forms · queries
                                                                   mutations · actions
                                                                     │
                                                         evaluate ──▶ Element tree
                                                                     │
                                          ┌──────────────────────────┴───────────────┐
                                     openui-dvui                                openui-tui
                                  (desktop window)                              (terminal)
```

## License

MIT. The vendored spec, fixtures, and Intelligent UI LibrarySpec are MIT, Copyright Thesys
Inc. (see [spec/LICENSE](spec/LICENSE)).
