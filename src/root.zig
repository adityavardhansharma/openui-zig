//! OpenUI Lang for Zig.
//!
//! A conforming client for OpenUI Lang 1.0: the parser, the streaming parser, the
//! evaluator, and the runtime (state, forms, actions, queries and mutations). It has no
//! UI dependency. Renderers, such as `openui-dvui`, draw the trees it produces.

pub const ecma = @import("ecma.zig");
pub const value = @import("value.zig");
pub const library = @import("library.zig");
pub const errors = @import("errors.zig");
pub const schema = @import("schema.zig");
pub const collate = @import("collate.zig");
pub const materialize = @import("materialize.zig");
pub const eval = @import("eval.zig");
pub const parser = @import("parser.zig");
pub const regex = @import("regex.zig");
pub const rules = @import("rules.zig");
pub const merge = @import("merge.zig");
pub const serialize = @import("serialize.zig");
pub const summary = @import("summary.zig");
pub const store = @import("store.zig");
pub const runtime = @import("runtime.zig");
pub const message = @import("message.zig");
pub const prompt = @import("prompt.zig");
pub const pacer = @import("pacer.zig");
pub const lexer = @import("lexer.zig");
pub const ast = @import("ast.zig");
pub const expr = @import("expr.zig");
pub const builtins = @import("builtins.zig");
pub const source = @import("source.zig");
pub const statements = @import("statements.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
