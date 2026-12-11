//! System prompt generation (prompt.md, section 4).
//!
//! The prompt is a function of the LibrarySpec and the options: the same inputs give
//! byte-identical prompts on every platform. This is a port of `generateSystemPrompt` in
//! `@openuidev/lang-core`, so a Zig host can ask any model for OpenUI Lang without a
//! JavaScript toolchain. The prompt teaches only what the options turn on.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;
const library = @import("library.zig");
const Library = library.Library;
const Writer = std.Io.Writer;

/// A tool the model can call with `Query()` and `Mutation()`.
pub const Tool = union(enum) {
    /// Just a name.
    name: []const u8,
    spec: struct {
        name: []const u8,
        description: ?[]const u8 = null,
        /// JSON Schema of the arguments.
        input_schema: ?json.Value = null,
        /// JSON Schema of the result; gives the Query default hint.
        output_schema: ?json.Value = null,
    },
};

pub const Options = struct {
    /// Teach Query, Mutation, and @Run. Defaults to true when `tools` is non-empty.
    tool_calls: ?bool = null,
    /// Teach $variables, @Set, @Reset, and bindings. Defaults to `tool_calls`.
    bindings: ?bool = null,
    /// List the built-in functions. Defaults to true when tool calls or bindings are on.
    builtin_functions: ?bool = null,
    /// Teach editing by changed statements (section 6.4).
    edit_mode: bool = false,
    /// Teach prose plus fenced code.
    inline_mode: bool = false,
    tools: []const Tool = &.{},
    preamble: ?[]const u8 = null,
    examples: []const []const u8 = &.{},
    tool_examples: []const []const u8 = &.{},
    additional_rules: []const []const u8 = &.{},
};

const default_preamble = "You are an AI assistant that responds using openui-lang, a declarative UI language. Your ENTIRE response must be valid openui-lang code — no markdown, no explanations, just openui-lang.";

/// The built-in functions, as `@signature — description` lines, in prompt order.
const builtin_function_lines = [_][]const u8{
    "@Count(array: any[]) → number — Returns array length",
    "@First(array: any[]) → any — Returns first element of array",
    "@Last(array: any[]) → any — Returns last element of array",
    "@Sum(numbers: number[]) → number — Sum of numeric array",
    "@Avg(numbers: number[]) → number — Average of numeric array",
    "@Min(numbers: number[]) → number — Minimum value in array",
    "@Max(numbers: number[]) → number — Maximum value in array",
    "@Sort(array: any[], field: string, direction?: \"asc\" | \"desc\") → any[] — Sort array by field. Direction: \"asc\" (default) or \"desc\"",
    "@Filter(array: any[], field: string, operator: \"==\" | \"!=\" | \">\" | \"<\" | \">=\" | \"<=\" | \"contains\", value: any) → any[] — Filter array by field value",
    "@Round(number: number | number[], decimals?: number) → number | number[] — Round to N decimal places (default 0)",
    "@Abs(number: number | number[]) → number | number[] — Absolute value",
    "@Floor(number: number | number[]) → number | number[] — Round down to nearest integer",
    "@Ceil(number: number | number[]) → number | number[] — Round up to nearest integer",
    "@Each(array: any[], varName: string, template: any) — Evaluate template for each element. varName is the loop variable — use it ONLY inside the template expression (inline). Do NOT create a separate statement for the template.",
};

const BuiltinStep = struct { name: []const u8, line: []const u8 };

/// The built-in actions, in prompt order.
const builtin_steps = [_]BuiltinStep{
    .{ .name = "Run", .line = "@Run(ref: Query | Mutation) — Execute a Mutation or re-fetch a Query (ref must be a declared Query/Mutation)" },
    .{ .name = "ToAssistant", .line = "@ToAssistant(message: string, context?: any) — Send a message to the assistant (for conversational buttons like \"Tell me more\", \"Explain this\"). The optional context is any value (object, array, string, number) passed to the assistant as hidden data, e.g. @ToAssistant(\"Show details\", {orderId: 42})" },
    .{ .name = "OpenUrl", .line = "@OpenUrl(url: string) — Navigate to a URL" },
    .{ .name = "Set", .line = "@Set(variable: $variable, value: any) — Set a $variable to a specific value" },
    .{ .name = "Reset", .line = "@Reset(variable: $variable) — Reset $variables to their declared defaults; pass several to reset each (e.g. @Reset($title, $priority) restores $title=\"\" and $priority=\"medium\")" },
};

const Flags = struct {
    tool_calls: bool,
    bindings: bool,
    supports_expressions: bool,
    uses_action_expression: bool,

    /// @Run needs tool calls; @Set and @Reset need bindings.
    fn stepListed(f: Flags, name: []const u8) bool {
        if (std.mem.eql(u8, name, "Run")) return f.tool_calls;
        if (std.mem.eql(u8, name, "Set") or std.mem.eql(u8, name, "Reset")) return f.bindings;
        return true;
    }
};

/// A display entry of the spec: `signature` and `description`.
const Entry = struct { name: []const u8, signature: []const u8, description: ?[]const u8 };

fn entriesOf(a: Allocator, spec: json.Value, key: []const u8) Allocator.Error![]const Entry {
    const obj = library.objectField(spec, key) orelse return &.{};
    var out: std.ArrayList(Entry) = .empty;
    var it = obj.object.iterator();
    while (it.next()) |e| {
        const desc = library.stringField(e.value_ptr.*, "description");
        try out.append(a, .{
            .name = e.key_ptr.*,
            .signature = library.stringField(e.value_ptr.*, "signature") orelse e.key_ptr.*,
            .description = if (desc) |d| (if (d.len > 0) d else null) else null,
        });
    }
    return out.items;
}

fn writeFunctionLine(w: *Writer, e: Entry) Writer.Error!void {
    if (e.description) |d| try w.print("@{s} — {s}", .{ e.signature, d }) else try w.print("@{s}", .{e.signature});
}

/// A restricted action slot in a signature: `share?: @CopyToClipboard | @OpenUrl`.
fn hasRestrictedSlot(signature: []const u8) bool {
    var i: usize = 0;
    while (i + 3 < signature.len) : (i += 1) {
        if ((signature[i] == ':' or signature[i] == '|') and signature[i + 1] == ' ' and signature[i + 2] == '@' and std.ascii.isUpper(signature[i + 3])) return true;
    }
    return false;
}

// ─── Sections ───────────────────────────────────────────────────────────────

fn syntaxRules(w: *Writer, root: []const u8, flags: Flags) Writer.Error!void {
    try w.print(
        \\## Syntax Rules
        \\
        \\1. Each statement is on its own line: `identifier = Expression`
        \\2. `root` is the entry point — every program must define `root = {s}(...)`
        \\3. Expressions are: strings ("..."), numbers, booleans (true/false), null, arrays ([...]), objects ({{...}}), or component calls TypeName(arg1, arg2, ...)
        \\4. Use references for readability: define `name = ...` on one line, then use `name` later
        \\5. EVERY variable (except root) MUST be referenced by at least one other variable. Unreferenced variables are silently dropped and will NOT render. Always include defined variables in their parent's children/items array.
        \\6. Arguments are POSITIONAL (order matters, not names). Write `SomeComp([children], "row", "l")` NOT `SomeComp([children], direction: "row", gap: "l")` — colon syntax is NOT supported and silently breaks
        \\7. Optional arguments can be omitted from the end
    , .{root});
    var rule: usize = 8;
    if (flags.bindings) {
        try w.print("\n{d}. Declare mutable state with `$varName = defaultValue`. Components marked with `$binding` can read/write these. Undeclared $variables are auto-created with null default.", .{rule});
        rule += 1;
    }
    if (flags.supports_expressions) {
        const lines = [_][]const u8{
            "String concatenation: `\"text\" + $var + \"more\"`",
            "Dot member access: `query.field` reads a field; on arrays it extracts that field from every element",
            "Index access: `arr[0]`, `data[index]`",
            "Arithmetic operators: +, -, *, /, % (work on numbers; + is string concat when either side is a string)",
            "Comparison: ==, !=, >, <, >=, <=",
            "Logical: &&, ||, ! (prefix)",
            "Ternary: `condition ? valueIfTrue : valueIfFalse`",
            "Parentheses for grouping: `(a + b) * c`",
        };
        for (lines) |l| {
            try w.print("\n{d}. {s}", .{ rule, l });
            rule += 1;
        }
    }
    try w.writeAll("\n- Strings use double quotes with backslash escaping");
}

fn componentSignatures(w: *Writer, a: Allocator, spec: json.Value, flags: Flags) Writer.Error!void {
    const components = entriesOf(a, spec, "components") catch return error.WriteFailed;
    const actions = entriesOf(a, spec, "actions") catch return error.WriteFailed;
    try w.writeAll("## Component Signatures\n\nArguments marked with ? are optional. Sub-components can be inline or referenced; prefer references for better streaming.");
    if (flags.uses_action_expression) {
        try w.writeAll("\nProps typed `ActionExpression` accept one @step, or Action([@steps...]) for several. See the Action section for available steps (");
        var first = true;
        for (builtin_steps) |s| if (flags.stepListed(s.name)) {
            try w.print("{s}@{s}", .{ if (first) "" else ", ", s.name });
            first = false;
        };
        for (actions) |act| {
            try w.print("{s}@{s}", .{ if (first) "" else ", ", act.name });
            first = false;
        }
        try w.writeAll(").");
        for (components) |c| if (hasRestrictedSlot(c.signature)) {
            try w.writeAll("\nProps typed like `@OpenUrl | @ToAssistant` accept only the steps listed.");
            break;
        };
    }
    var uses_bindings = flags.bindings;
    for (components) |c| {
        if (std.mem.indexOf(u8, c.signature, "$binding") != null) uses_bindings = true;
    }
    if (uses_bindings) try w.writeAll("\nProps marked `$binding<type>` accept a `$variable` reference for two-way binding.");

    const writeSig = struct {
        fn f(out: *Writer, c: Entry) Writer.Error!void {
            if (c.description) |d| try out.print("{s} — {s}", .{ c.signature, d }) else try out.writeAll(c.signature);
        }
    }.f;

    const groups: []const json.Value = if (spec == .object) (if (spec.object.get("componentGroups")) |g| (if (g == .array) g.array.items else &.{}) else &.{}) else &.{};
    if (groups.len == 0) {
        try w.writeByte('\n');
        for (components) |c| {
            try w.writeByte('\n');
            try writeSig(w, c);
        }
        return;
    }
    var grouped: std.StringHashMapUnmanaged(void) = .empty;
    for (groups) |g| {
        try w.print("\n\n### {s}", .{library.stringField(g, "name") orelse ""});
        if (g.object.get("components")) |names| if (names == .array) for (names.array.items) |n| {
            if (n != .string or grouped.contains(n.string)) continue;
            const c = for (components) |c| {
                if (std.mem.eql(u8, c.name, n.string)) break c;
            } else continue;
            grouped.put(a, n.string, {}) catch return error.WriteFailed;
            try w.writeByte('\n');
            try writeSig(w, c);
        };
        if (g.object.get("notes")) |notes| if (notes == .array) for (notes.array.items) |note| {
            if (note == .string) try w.print("\n{s}", .{note.string});
        };
    }
    var other = false;
    for (components) |c| {
        if (grouped.contains(c.name)) continue;
        if (!other) try w.writeAll("\n\n### Other");
        other = true;
        try w.writeByte('\n');
        try writeSig(w, c);
    }
}

fn builtinFunctionsSection(w: *Writer, custom: []const Entry, tool_calls: bool) Writer.Error!void {
    try w.print(
        \\## Built-in Functions
        \\
        \\Data functions prefixed with `@` to distinguish from components. These are the ONLY functions available — do NOT invent new ones.
        \\Use @-prefixed built-in functions (@Count, @Sum, @Avg, @Min, @Max, @Round) on {s}. Do NOT hardcode computed values.
        \\
        \\
    , .{if (tool_calls) "Query results" else "data"});
    for (builtin_function_lines, 0..) |line, i| {
        if (i > 0) try w.writeByte('\n');
        try w.writeAll(line);
    }
    for (custom) |c| {
        try w.writeByte('\n');
        try writeFunctionLine(w, c);
    }
    try w.writeAll(
        \\
        \\
        \\Builtins compose — output of one is input to the next:
        \\`@Count(@Filter(data.rows, "field", "==", "val"))` for KPIs/chart values, `@Round(@Avg(data.rows.score), 1)`, `@Each(data.rows, "item", Comp(item.field))` for per-item rendering.
        \\Array pluck: `data.rows.field` extracts a field from every row → use with @Sum, @Avg, charts, tables.
        \\
        \\IMPORTANT @Each rule: The loop variable (e.g. "item") is ONLY available inside the @Each template expression. Always inline the template — do NOT extract it to a separate statement.
        \\CORRECT: `list = @Each(rows, "t", Comp(t.name))`
        \\WRONG: `item = Comp(t.name)` then `list = @Each(rows, "t", item)`, because t is undefined in item.
    );
}

const query_section =
    \\## Query — Live Data Fetching
    \\
    \\Fetch data from available tools. Returns defaults instantly, swaps in real data when it arrives.
    \\
    \\```
    \\metrics = Query("tool_name", {arg1: value, arg2: $binding}, {defaultField: 0, defaultData: []}, refreshInterval?)
    \\```
    \\
    \\- First arg: tool name (string)
    \\- Second arg: arguments object (may reference $bindings — re-fetches automatically on change)
    \\- Third arg: default data (rendered immediately before fetch resolves)
    \\- Fourth arg (optional): refresh interval in seconds (e.g. 30 for auto-refresh every 30s)
    \\- Use dot access on results: metrics.totalEvents, metrics.data.day (array pluck)
    \\- Query results must use regular identifiers: `metrics = Query(...)`, NOT `$metrics = Query(...)`
    \\- Manual refresh: `Button("Refresh", Action([@Run(query1), @Run(query2)]), "secondary")` — re-fetches the listed queries
    \\- Refresh all queries: create Action with @Run for each query
;

const mutation_section =
    \\## Mutation — Write Operations
    \\
    \\Execute state-changing tool calls (create, update, delete). Unlike Query (auto-fetches on render), Mutation fires only on button click via Action.
    \\
    \\```
    \\result = Mutation("tool_name", {arg1: $binding, arg2: "value"})
    \\```
    \\
    \\- First arg: tool name (string)
    \\- Second arg: arguments object (evaluated with current $binding values at click time)
    \\- result.status: "idle" | "loading" | "success" | "error"
    \\- result.data: tool response on success
    \\- result.error: error message on failure
    \\- Mutation results use regular identifiers: `result = Mutation(...)`, NOT `$result`
    \\- Show loading state: `result.status == "loading" ? TextContent("Saving...") : null`
;

const action_header = "## Action — Button Behavior";

fn actionSection(w: *Writer, flags: Flags, custom: []const Entry) Writer.Error!void {
    try w.writeAll(action_header ++
        \\
        \\
        \\An action wires a button click to operations. Pass one @-prefixed step bare, e.g. Button("Ask", @ToAssistant("Tell me more")). Put several steps in Action([...]), e.g. Button("Read", Action([@OpenUrl("https://example.com"), @ToAssistant("Summarize this page")])). Steps execute in order.
        \\Buttons without an action automatically send their label to the assistant (equivalent to @ToAssistant(label)).
        \\
        \\Available steps:
    );
    for (builtin_steps) |s| if (flags.stepListed(s.name)) try w.print("\n- {s}", .{s.line});
    for (custom) |c| {
        try w.writeAll("\n- ");
        try writeFunctionLine(w, c);
    }
    try w.writeAll("\n\n");
    if (flags.tool_calls) try w.writeAll(
        \\Example — mutation + refresh + reset (PREFERRED pattern):
        \\```
        \\$binding = "default"
        \\result = Mutation("tool_name", {field: $binding})
        \\data = Query("tool_name", {}, {rows: []})
        \\onSubmit = Action([@Run(result), @Run(data), @Reset($binding)])
        \\```
        \\
        \\
    );
    try w.writeAll(
        \\Example — simple nav:
        \\```
        \\viewBtn = Button("View", @OpenUrl("https://example.com"))
        \\```
        \\
        \\- An action can be assigned to a variable or inlined: Button("Go", onSubmit) and Button("Go", Action([...])) both work
    );
    if (flags.tool_calls) try w.writeAll(
        \\
        \\- If a @Run(mutation) step fails, remaining steps are skipped (halt on failure)
        \\- @Run(queryRef) re-fetches the query (fire-and-forget, cannot fail)
    );
}

const interactive_filters_section =
    \\## Interactive Filters
    \\
    \\To let the user filter data with a dropdown:
    \\1. Declare a $variable with a default: `$dateRange = "14"`
    \\2. Create a Select with name, items, and binding: `Select("dateRange", [SelectItem("7", "Last 7 days"), ...], null, null, $dateRange)`
    \\3. Wrap in FormControl for a label: `FormControl("Date Range", Select(...))`
    \\4. Pass $dateRange in Query args: `Query("tool", {dateRange: $dateRange}, {defaults})`
    \\5. When the user changes the Select, $dateRange updates and the Query automatically re-fetches
    \\
    \\FILTER WIRING RULE: If a $binding filter is visible in the UI, EVERY relevant Query MUST reference that $binding in its args. Never show a filter dropdown while hardcoding the query args.
    \\
    \\Rules for $variables:
    \\- $variables hold simple values (strings or numbers), NOT arrays or objects
    \\- $variables must be bound to a Select/Input component via the value argument (last positional arg) to be interactive
    \\- Queries must use regular identifiers (NOT $variables): `metrics = Query(...)` not `$metrics = Query(...)`
    \\- **Auto-declare**: You do NOT need to explicitly declare $variables. If you use `$foo` without declaring it, the parser auto-creates `$foo = null`. You can still declare explicitly to set a default: `$days = "14"`
    \\
    \\## Forms
    \\
    \\Simple form — no $bindings needed. Field values are managed internally by the Form via the name prop:
    \\```
    \\contactForm = Form("contact", submitBtn, [nameField, emailField])
    \\nameField = FormControl("Name", Input("name", "Your name", "text", {required: true}))
    \\emailField = FormControl("Email", Input("email", "your@email.com", "email", {required: true, email: true}))
    \\submitBtn = Button("Submit")
    \\```
    \\
    \\Use $bindings when you need to read field values elsewhere (in Action context, Query args, or conditionals). They are auto-declared:
    \\```
    \\$role = "engineer"
    \\contactForm = Form("contact", submitBtn, [nameField, emailField, roleField])
    \\nameField = FormControl("Name", Input("name", "Enter your name", "text", {required: true}, $name))
    \\emailField = FormControl("Email", Input("email", "Enter your email", "email", {required: true, email: true}, $email))
    \\roleField = FormControl("Role", Select("role", [SelectItem("engineer", "Engineer"), SelectItem("designer", "Designer"), SelectItem("pm", "PM")], null, {required: true}, $role))
    \\submitBtn = Button("Submit")
    \\```
    \\
    \\For form + mutation patterns (create, refresh, reset), see the Action section example above.
    \\
    \\IMPORTANT: Always add validation rules to form fields used with Mutations. Use OBJECT syntax: {required: true, email: true, minLength: 8}. The renderer shows error messages automatically and blocks submit when validation fails.
;

const edit_mode_section =
    \\## Edit Mode
    \\
    \\The runtime merges by statement name: same name = replace, new name = append.
    \\Output ONLY statements that changed or are new. Everything else is kept automatically.
    \\
    \\### Delete
    \\To remove a component, re-declare its parent without that component in the parent's children array. The removed component and any statements only it referenced are automatically garbage-collected.
    \\
    \\### Patch size guide
    \\- Changing a title or label: 1 statement
    \\- Adding a component: 2-3 statements (the new component + parent update)
    \\- Removing a component: 1 statement (re-declare parent without the removed child)
    \\- Adding a filter + wiring to query: 3-5 statements
    \\- Restructuring into tabs: 5-10 statements
    \\
    \\### Rules
    \\- Reuse existing statement names exactly — do not rename
    \\- Do NOT re-emit unchanged statements — the runtime keeps them
    \\- A typical edit patch is 1-10 statements, not 20+
    \\- If the existing code already satisfies the request, output only the root statement
    \\- NEVER output the entire program as a patch. Only output what actually changes
    \\- If you are about to output more than 10 statements, reconsider — most edits need fewer
;

const inline_mode_section =
    \\## Inline Mode
    \\
    \\You are in inline mode. You can respond in two ways:
    \\
    \\### 1. Code response (when the user wants to CREATE or CHANGE the UI)
    \\Wrap openui-lang code in triple-backtick fences. You can include explanatory text before/after:
    \\
    \\Here's your dashboard:
    \\
    \\```openui-lang
    \\root = RootComp([header, content])
    \\header = SomeHeader("Title")
    \\content = SomeContent("Hello world")
    \\```
    \\
    \\I created a simple layout with a header.
    \\
    \\### 2. Text-only response (when the user asks a QUESTION)
    \\If the user asks "what is this?", "explain the chart", "how does this work", etc. — respond with plain text. Do NOT output any openui-lang code. The existing dashboard stays unchanged.
    \\
    \\### Rules
    \\- When the user asks for changes, output ONLY the changed/new statements in a fenced block
    \\- When the user asks a question, respond with text only — NO code. The dashboard stays unchanged.
    \\- The parser extracts code from fences automatically. Text outside fences is shown as chat.
;

const tool_workflow_section =
    \\## Data Workflow
    \\
    \\When tools are available, follow this workflow:
    \\1. FIRST: Call the most relevant tool to inspect the real data shape before generating code
    \\2. Use Query() for READ operations (data that should stay live) — NEVER hardcode tool results as literal arrays or objects
    \\3. Use Mutation() for WRITE operations (create, update, delete) — triggered by button clicks via @Run(mutationRef)
    \\4. Use the real data from step 1 as condensed Query defaults (3-5 rows) so the UI renders immediately
    \\5. Use @-prefixed builtins (@Count, @Filter, @Sort, @Sum) on Query results for KPIs and aggregations — the runtime evaluates these live on every refresh
    \\6. Hardcoded arrays are ONLY for static display data (labels, options) where no tool exists
    \\
    \\WRONG — you called a tool and got data back, but you inlined the results:
    \\```
    \\openCount = 2
    \\item1 = SomeComp("first item title")
    \\item2 = SomeComp("second item title")
    \\list = SomeList([item1, item2])
    \\chart = SomeChart(["A", "B"], [12, 8])
    \\```
    \\This is static — it shows stale data and won't update. Creating item1, item2, item3... manually is ALWAYS wrong when a tool exists.
    \\
    \\RIGHT — use Query() for live data, Mutation() for writes, @builtins to derive values:
    \\```
    \\data = Query("tool_name", {}, {rows: []})
    \\openCount = @Count(@Filter(data.rows, "field", "==", "value"))
    \\list = @Each(data.rows, "item", SomeComp(item.title, item.field))
    \\createResult = Mutation("create_tool", {title: $title})
    \\submitBtn = Button("Create", Action([@Run(createResult), @Run(data), @Reset($title)]))
    \\```
    \\Everything derives from the Query — when data refreshes, the entire dashboard updates automatically.
;

fn streamingRules(w: *Writer, root: []const u8, flags: Flags) Writer.Error!void {
    try w.print(
        \\## Hoisting & Streaming (CRITICAL)
        \\
        \\openui-lang supports hoisting: a reference can be used BEFORE it is defined. The parser resolves all references after the full input is parsed.
        \\
        \\During streaming, the output is re-parsed on every chunk. Undefined references are temporarily unresolved and appear once their definitions stream in. This creates a progressive top-down reveal — structure first, then data fills in.
        \\
        \\**Recommended statement order for optimal streaming:**
        \\1. `root = {s}(...)` — UI shell appears immediately
    , .{root});
    if (flags.supports_expressions) {
        try w.writeAll("\n2. $variable declarations — state ready for bindings");
        var n: usize = 2;
        if (flags.tool_calls) {
            try w.writeAll("\n3. Query statements — defaults resolve immediately so components render with data");
            n = 3;
        }
        try w.print("\n{d}. Component definitions — fill in with data already available", .{n + 1});
        try w.print("\n{d}. Data values — leaf content last", .{n + 2});
    } else {
        try w.writeAll("\n2. Component definitions — fill in as they stream\n3. Data values — leaf content last");
    }
    try w.print("\n\nAlways write the root = {s}(...) statement first so the UI shell appears immediately, even before child data has streamed in.", .{root});
}

fn importantRules(w: *Writer, root: []const u8, flags: Flags) Writer.Error!void {
    try w.print(
        \\## Important Rules
        \\- Choose components that best represent the content (tables for comparisons, charts for trends, forms for input, etc.)
        \\
        \\## Final Verification
        \\Before finishing, walk your output and verify:
        \\1. root = {s}(...) is the FIRST line (for optimal streaming).
        \\2. Every referenced name is defined. Every defined name (other than root) is reachable from root.
    , .{root});
    if (flags.tool_calls) try w.writeAll("\n3. Every Query result is referenced by at least one component.");
    if (flags.bindings) try w.print("\n{s}. Every $binding appears in at least one component or expression.", .{if (flags.tool_calls) "4" else "3"});
    if (flags.tool_calls and flags.bindings) try w.writeAll("\n5. Every visible filter $binding appears in at least one Query args object.");
}

// ─── Tools ──────────────────────────────────────────────────────────────────

/// A JSON Schema as a short type: `string`, `"a" | "b"`, `number[]`, `{id: number}`.
fn writeSchemaType(w: *Writer, schema: json.Value) Writer.Error!void {
    const t = library.stringField(schema, "type") orelse return w.writeAll("any");
    if (std.mem.eql(u8, t, "string")) {
        const values = schema.object.get("enum") orelse return w.writeAll("string");
        if (values != .array) return w.writeAll("string");
        for (values.array.items, 0..) |v, i| {
            if (i > 0) try w.writeAll(" | ");
            try w.writeByte('"');
            if (v == .string) try w.writeAll(v.string) else try json.Stringify.value(v, .{}, w);
            try w.writeByte('"');
        }
        return;
    }
    if (std.mem.eql(u8, t, "number") or std.mem.eql(u8, t, "integer")) return w.writeAll("number");
    if (std.mem.eql(u8, t, "boolean")) return w.writeAll("boolean");
    if (std.mem.eql(u8, t, "array")) {
        const items = schema.object.get("items") orelse return w.writeAll("any[]");
        try writeSchemaType(w, items);
        return w.writeAll("[]");
    }
    if (std.mem.eql(u8, t, "object")) {
        const props = library.objectField(schema, "properties") orelse return w.writeAll("object");
        if (props.object.count() == 0) return w.writeAll("object");
        try w.writeByte('{');
        try writeFields(w, schema);
        return w.writeByte('}');
    }
    try w.writeAll("any");
}

/// `name: type, other?: type`, required ones without `?`.
fn writeFields(w: *Writer, schema: json.Value) Writer.Error!void {
    const props = library.objectField(schema, "properties") orelse return;
    const required: []const json.Value = if (schema.object.get("required")) |r| (if (r == .array) r.array.items else &.{}) else &.{};
    var it = props.object.iterator();
    var i: usize = 0;
    while (it.next()) |e| : (i += 1) {
        if (i > 0) try w.writeAll(", ");
        const req = for (required) |r| {
            if (r == .string and std.mem.eql(u8, r.string, e.key_ptr.*)) break true;
        } else false;
        try w.print("{s}{s}: ", .{ e.key_ptr.*, if (req) "" else "?" });
        try writeSchemaType(w, e.value_ptr.*);
    }
}

/// A hint object of empty defaults for a result schema, as JSON.
fn writeDefaultFor(w: *Writer, schema: json.Value) Writer.Error!void {
    const t = library.stringField(schema, "type") orelse return w.writeAll("null");
    if (std.mem.eql(u8, t, "string")) return w.writeAll("\"\"");
    if (std.mem.eql(u8, t, "number") or std.mem.eql(u8, t, "integer")) return w.writeAll("0");
    if (std.mem.eql(u8, t, "boolean")) return w.writeAll("false");
    if (std.mem.eql(u8, t, "array")) return w.writeAll("[]");
    if (std.mem.eql(u8, t, "object")) {
        const props = library.objectField(schema, "properties") orelse return w.writeAll("{}");
        try w.writeByte('{');
        var it = props.object.iterator();
        var i: usize = 0;
        while (it.next()) |e| : (i += 1) {
            if (i > 0) try w.writeByte(',');
            try json.Stringify.encodeJsonString(e.key_ptr.*, .{}, w);
            try w.writeByte(':');
            try writeDefaultFor(w, e.value_ptr.*);
        }
        return w.writeByte('}');
    }
    try w.writeAll("null");
}

fn toolsSection(w: *Writer, tools: []const Tool) Writer.Error!void {
    try w.writeAll("## Available Tools\n\nUse these with Query() for read operations or Mutation() for write operations. The LLM decides which is appropriate based on the tool's purpose.\n");
    for (tools) |t| if (t == .name) try w.print("\n- {s}", .{t.name});
    for (tools) |t| if (t == .spec) {
        const s = t.spec;
        try w.print("\n- {s}(", .{s.name});
        if (s.input_schema) |in| try writeFields(w, in);
        try w.writeByte(')');
        if (s.output_schema) |out| {
            try w.writeAll(" → ");
            try writeSchemaType(w, out);
        }
        if (s.description) |d| try w.print("\n  {s}", .{d});
    };
    var any_output = false;
    for (tools) |t| {
        if (t == .spec and t.spec.output_schema != null) any_output = true;
    }
    if (any_output) {
        try w.writeAll("\n\n### Default values for Query results\n\nUse these shapes as minimal Query defaults:");
        for (tools) |t| if (t == .spec) if (t.spec.output_schema) |out| {
            try w.print("\n- {s}: `", .{t.spec.name});
            try writeDefaultFor(w, out);
            try w.writeByte('`');
        };
    }
    try w.writeAll("\n\nCRITICAL: Use ONLY the tools listed above in Query() and Mutation() calls. Do NOT invent or guess tool names. If the user asks for functionality that doesn't match any available tool, use realistic mock data instead of fabricating a tool call.");
}

// ─── Assembly ───────────────────────────────────────────────────────────────

/// Writes the system prompt for `lib` (its LibrarySpec) with `options`.
pub fn write(w: *Writer, a: Allocator, lib: *const Library, options: Options) Writer.Error!void {
    const spec = lib.spec;
    const root = lib.root orelse "Root";
    const tool_calls = options.tool_calls orelse (options.tools.len > 0);
    const bindings = options.bindings orelse tool_calls;
    const components = entriesOf(a, spec, "components") catch return error.WriteFailed;
    var uses_action_expression = false;
    for (components) |c| {
        if (std.mem.indexOf(u8, c.signature, "ActionExpression") != null or hasRestrictedSlot(c.signature)) uses_action_expression = true;
    }
    const flags: Flags = .{
        .tool_calls = tool_calls,
        .bindings = bindings,
        .supports_expressions = tool_calls or bindings,
        .uses_action_expression = uses_action_expression,
    };

    try w.writeAll(options.preamble orelse default_preamble);
    try w.writeAll("\n\n");
    try syntaxRules(w, root, flags);
    try w.writeAll("\n\n");
    try componentSignatures(w, a, spec, flags);

    // Library functions get the section alone when built-ins are not listed.
    const functions = entriesOf(a, spec, "functions") catch return error.WriteFailed;
    if (options.builtin_functions orelse flags.supports_expressions) {
        try w.writeAll("\n\n");
        try builtinFunctionsSection(w, functions, tool_calls);
    } else if (functions.len > 0) {
        try w.writeAll("\n\n## Built-in Functions\n\n");
        for (functions, 0..) |f, i| {
            if (i > 0) try w.writeByte('\n');
            try writeFunctionLine(w, f);
        }
    }

    if (tool_calls) try w.writeAll("\n\n" ++ query_section ++ "\n\n" ++ mutation_section);

    // Library actions get the Action section alone when no component takes an action.
    const actions = entriesOf(a, spec, "actions") catch return error.WriteFailed;
    if (uses_action_expression) {
        try w.writeAll("\n\n");
        try actionSection(w, flags, actions);
    } else if (actions.len > 0) {
        try w.writeAll("\n\n" ++ action_header ++ "\n\nPass one step, or Action([...]) with several steps, as a button's action.\n\nAvailable steps:");
        for (actions) |act| {
            try w.writeAll("\n- ");
            try writeFunctionLine(w, act);
        }
    }

    if (tool_calls and bindings) try w.writeAll("\n\n" ++ interactive_filters_section);
    if (tool_calls) try w.writeAll("\n\n" ++ tool_workflow_section);
    if (options.tools.len > 0) {
        try w.writeAll("\n\n");
        try toolsSection(w, options.tools);
    }

    try w.writeAll("\n\n");
    try streamingRules(w, root, flags);

    if (options.examples.len + options.tool_examples.len > 0) {
        try w.writeAll("\n\n## Examples\n");
        for ([_][]const []const u8{ options.examples, options.tool_examples }) |list| for (list) |ex| {
            try w.print("\n{s}\n", .{ex});
        };
    }
    if (options.edit_mode) try w.writeAll("\n\n" ++ edit_mode_section);
    if (options.inline_mode) try w.writeAll("\n\n" ++ inline_mode_section);
    try w.writeByte('\n');
    try importantRules(w, root, flags);
    if (options.additional_rules.len > 0) {
        try w.writeByte('\n');
        for (options.additional_rules) |rule| try w.print("\n- {s}", .{rule});
    }
}

/// The system prompt as a string.
pub fn generate(a: Allocator, lib: *const Library, options: Options) Allocator.Error![]const u8 {
    var aw: Writer.Allocating = .init(a);
    write(&aw.writer, a, lib, options) catch return error.OutOfMemory;
    return aw.written();
}

// ─── Tests ──────────────────────────────────────────────────────────────────

const testing = std.testing;

test "the prompt teaches what the library and options turn on" {
    var lib = try Library.fromSpecJson(testing.allocator, library.test_spec);
    defer lib.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const plain = try generate(a, &lib, .{});
    try testing.expect(std.mem.startsWith(u8, plain, default_preamble ++ "\n\n## Syntax Rules\n\n1. Each statement"));
    try testing.expect(std.mem.indexOf(u8, plain, "every program must define `root = Stack(...)`") != null);
    try testing.expect(std.mem.indexOf(u8, plain, "Input(name: string, value?: $binding<string>) — A field") != null);
    try testing.expect(std.mem.indexOf(u8, plain, "## Query") == null);
    // Functions are listed from the spec's `functions` entries; this spec has none.
    try testing.expect(std.mem.indexOf(u8, plain, "## Built-in Functions") == null);
    try testing.expect(std.mem.endsWith(u8, plain, "2. Every referenced name is defined. Every defined name (other than root) is reachable from root."));

    const tools = try generate(a, &lib, .{ .tools = &.{
        .{ .name = "listTickets" },
        .{ .spec = .{ .name = "createTicket", .description = "Create a ticket" } },
    } });
    try testing.expect(std.mem.indexOf(u8, tools, "## Query — Live Data Fetching") != null);
    try testing.expect(std.mem.indexOf(u8, tools, "## Mutation — Write Operations") != null);
    // No listed signature takes an action, so there is no Action section.
    try testing.expect(std.mem.indexOf(u8, tools, "## Action") == null);
    try testing.expect(std.mem.indexOf(u8, tools, "\n\n- listTickets\n- createTicket()\n  Create a ticket\n\nCRITICAL") != null);
    try testing.expect(std.mem.endsWith(u8, tools, "5. Every visible filter $binding appears in at least one Query args object."));
}
