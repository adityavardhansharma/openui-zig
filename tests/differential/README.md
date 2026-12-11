# Differential testing against the official implementation

Runs the official `@openuidev/lang-core` 1.3.0 and OpenZigUI on the same corpus and diffs
the canonical summaries: batch parses, the state after every streamed chunk (chunk sizes
1, 3, 7, 23 and random), and generated system prompts.

    python3 gen.py 4000 7                  # corpus.json: fixtures, edge cases, random programs, prompts
    node ref.mjs corpus.json ref.json      # in a folder with @openuidev/lang-core and zod installed
    zig build && ./zig-out/bin/openui-diff corpus.json zig.json
    python3 compare.py .

Last run: 4,150 cases and 701,938 streamed states compared. All prompts are byte-identical.
The remaining differences are classified by `compare.py`: the reference contradicting its
own batch parse at stream end (spec section 4 requires them equal; OpenZigUI follows the
spec), reference stack overflows on self-referencing values, an implementation-defined
partial `\u` escape, and the reference's summarizer printing unevaluated component values.
