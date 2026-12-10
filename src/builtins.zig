//! The reserved names of OpenUI Lang (language.md, section 1.3): built-in functions,
//! built-in actions, `Action`, and the statement forms `Query` and `Mutation`.

const std = @import("std");

pub const Function = enum {
    Count,
    First,
    Last,
    Sum,
    Avg,
    Min,
    Max,
    Sort,
    Filter,
    Round,
    Abs,
    Floor,
    Ceil,
    Each,

    /// Positional parameter names, as the prompt and the reference runtime name them.
    pub fn params(f: Function) []const []const u8 {
        return switch (f) {
            .Count, .First, .Last => &.{"array"},
            .Sum, .Avg, .Min, .Max => &.{"numbers"},
            .Sort => &.{ "array", "field", "direction" },
            .Filter => &.{ "array", "field", "operator", "value" },
            .Round => &.{ "number", "decimals" },
            .Abs, .Floor, .Ceil => &.{"number"},
            .Each => &.{ "array", "varName", "template" },
        };
    }
};

pub const Step = enum {
    Run,
    ToAssistant,
    OpenUrl,
    Set,
    Reset,

    pub fn params(s: Step) []const []const u8 {
        return switch (s) {
            .Run => &.{"ref"},
            .ToAssistant => &.{ "message", "context" },
            .OpenUrl => &.{"url"},
            .Set => &.{ "variable", "value" },
            .Reset => &.{"variable"},
        };
    }
};

pub fn function(name: []const u8) ?Function {
    return std.meta.stringToEnum(Function, name);
}

pub fn step(name: []const u8) ?Step {
    return std.meta.stringToEnum(Step, name);
}

/// A built-in function, a built-in action, or `Action`.
pub fn isBuiltin(name: []const u8) bool {
    return function(name) != null or step(name) != null or std.mem.eql(u8, name, "Action");
}

/// A built-in action or `Action`.
pub fn isBuiltinStep(name: []const u8) bool {
    return step(name) != null or std.mem.eql(u8, name, "Action");
}

/// `Query` or `Mutation`: statement forms, valid only as a whole right-hand side.
pub fn isReservedCall(name: []const u8) bool {
    return std.mem.eql(u8, name, "Query") or std.mem.eql(u8, name, "Mutation");
}

test "reserved names" {
    try std.testing.expect(isBuiltin("Count"));
    try std.testing.expect(isBuiltin("Action"));
    try std.testing.expect(isBuiltin("ToAssistant"));
    try std.testing.expect(!isBuiltin("Upper"));
    try std.testing.expect(isReservedCall("Query"));
    try std.testing.expect(!isReservedCall("Action"));
}
