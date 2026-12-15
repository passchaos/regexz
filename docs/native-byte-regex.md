# Typed byte regex frontend

`Regex.initBridged` explicitly selects a byte Thompson program. It reuses the
ordinary parser, ordered Pike threads and capture storage. Unicode sets use
the existing `utf8_set` automaton, so a Unicode atom still consumes a complete
valid UTF-8 scalar while a raw atom consumes one byte. Search offsets and
capture spans address the original input bytes.

The source adapter supplies `SourceBridge { source, atoms, config }`.
`AtomSpan { start, end, atom }` attaches a `model.NativeAtom` to an exact source
range. An atom is either a 256-bit `byte_set` or a
`native_types.Assertion { kind, terminator }`. The placeholder must occupy a
complete parser atom outside a class or comment. Spans must be sorted,
nonempty, nonoverlapping and on source UTF-8 boundaries; every span must be
consumed by the parser. The source and sidecar are borrowed during compilation
and can be released after `initBridged` returns.

For example, the first capture below consumes a raw `0xff`, followed by a
Unicode literal and a normal capture:

```zig
const source = "(?<raw>.)é(?<tail>[ab]+)";
const atoms = [_]regexz.AtomSpan{.{
    .start = 7,
    .end = 8,
    .atom = .{ .byte_set = .{ 0, 0, 0, @as(u64, 1) << 63 } },
}};
var regex = try regexz.Regex.initBridged(allocator, .{
    .source = source,
    .atoms = &atoms,
}, .{});
defer regex.deinit();
var captures = try regexz.Captures.init(allocator, regex.program);
defer captures.deinit(allocator);
const match = try regex.find(allocator, "x\xfféab!", &captures);
```

Typed assertions include absolute text boundaries, lines with a chosen ASCII
terminator, CR/LF/CRLF lines, ASCII and Rust Unicode word boundaries, and
individual word halves for a caller's whole-word wrapper. They evaluate on the
original input, retaining the prefix before a nonzero search offset and the
physical EOF. Rust Unicode word classification uses Alphabetic, Mark,
Decimal_Number, Connector_Punctuation and Join_Control. Invalid UTF-8 follows
the individual boundary's byte-context rules; negated Unicode boundaries
require valid neighboring scalars.

`config.line_ban` removes one or two ASCII terminator bytes from consuming
atoms before UTF-8 expansion. An atom that becomes empty because of this rule
returns `LineTerminatorInPattern`. Single-atom alternatives are normalized
into a class before the rule is applied. `config.banned_byte` rejects singleton
consumers of its ASCII byte while allowing wider classes. Captures keep their
original numbering through these transformations.

The compiled `Program.linear_bytes` selects Pike directly for search, captures,
full match and replacement. All consumers advance by one byte in the final
graph. Unicode expansion preserves each atom's quantifier and continuation.
The native path does not use the backtracking step or choice budget, or the
legacy Pike capture threshold. Compilation still enforces
`Limits.max_instructions` on the expanded program, and workspace allocation
checks its instruction/capture size. `pike.Workspace.stats` exposes byte,
thread, closure and capture-copy work for deterministic scaling checks.

Adapters may also set `Limits.max_native_program_bytes` to bound final native
instructions and range storage. The compiler checks the expansion cost before
emission and checks actual storage as it emits. Repeated Unicode atoms reuse
their compact UTF-8 automaton. The instruction count limit still applies;
ordinary callers keep the existing 8192 default. Zgrep explicitly chooses a
100 MiB native IR budget and a separate instruction count ceiling. This byte
budget describes final IR storage, rather than total compilation or capture
workspace memory; regexz and Rust use different IR layouts.

Native empty-match iteration and replacement advance by one byte. A caller
that exposes only Unicode boundaries must apply its own output policy. The
bridge accepts regular syntax; general lookaround, backreferences and other
extended operations and `Limits.longest` return `UnsupportedRegexFeature`.
Native matching retains leftmost-first priority. Ordinary `Regex.init`
retains its existing automatic strategy selection.

The rune streaming scanner rejects native programs. The legacy search and set
DFA initializers also decline this mode so they cannot interpret already
expanded UTF-8 bytes as Unicode scalars a second time. A consuming library can
stream records into the native matcher, as zgrep does with its reader pipeline.

`Limits.syntax = .rust` additionally selects regex-syntax-compatible counted
repetitions (u32 decimals) and lets an adapter choose finite source, node,
instruction and byte-expansion limits. Ordinary programs containing Unicode
consumers are checked against an estimated byte expansion so compact rune IR
does not accept repetitions that a byte-expanded NFA budget would reject.
The default `.pcre` mode and its bounds are unchanged.

Serialization writes v6 for native programs and v5 for ordinary programs.
The reader accepts v4, v5 and v6. Native v6 stores byte consumers and typed
assertions, validates their mode, and recomputes the first-byte filter from the
accepted graph. Legacy opcode numbers remain unchanged. Older readers reject
v6.

Focused gates are available without invoking external oracles:

```sh
zig build test-lib -Dtest-filter=bridge -Dtest-filter=native -j1 --summary all
```

The tests cover spans and ownership, raw/Unicode captures, malformed input,
line rules, empty sets, serialization compatibility, allocation failures and
Pike work growth. End-to-end ripgrep comparison belongs to the consuming
adapter; zgrep's `tools/regex_resources.py` supplies complete finite 1/4 MiB
scans and records failures, raw outputs and input hashes.
