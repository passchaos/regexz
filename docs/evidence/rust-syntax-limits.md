# Rust syntax limits in regexz

Based on `e5a2c50`. `Limits.syntax = .rust` selects regex-syntax-compatible
counted repetitions and lets the caller choose finite resource limits. The
default `.pcre` mode, its 65535 quantifier bound, its 1000 repetition default
and all existing VM execution budgets are unchanged.

- Decimal counts parse as `u32`; overflow is `InvalidRegex` rather than a
  saturated `usize`. PCRE keeps its historical saturation plus bound check.
- Bounded and unbounded repeats measure the first compiled copy and reject
  before later copies can exhaust the instruction arena, so nested counts such
  as `(?:a{65536}){65536}` fail from one measured copy.
- Literal-set extraction now declines its small fast path when its own 1 KiB
  budget is exceeded instead of rejecting an otherwise valid regex.
- `byte_compile.estimate` exposes the byte-expansion cost without emitting a
  program. Rust-syntax ordinary programs use it as an acceptance proxy when
  they contain Unicode consumers; native programs already charge their final
  IR during lowering.

## Gates

Zig 0.16.0, serial `-j1`: Debug 522/522 and ReleaseFast 522/522. The new
`rust syntax limits` test covers `a{1001}`, `a{65536}`, u32 overflow,
`a{100000000}` rejection from the measured repeat preflight, 249/250 nesting,
and preserved default-mode rejection.

Consuming zgrep passed both levels of 366 library/28 CLI tests and all eight
matrices (10033 cases). Its `rust-compile-limits` evidence records the 33/33
RG16 acceptance probes and fixed-CPU measurements; this shared change makes no
standalone performance claim.

## Logs

- [rust-syntax-limits-debug.log](rust-syntax-limits-debug.log)：原始 181 bytes，SHA-256 `6301d20bb732cc1981831b90cb1a085a23783dc1510952dd0df686411408bbba`；只规范归档末尾换行。
- [rust-syntax-limits-release.log](rust-syntax-limits-release.log)：原始 182 bytes，SHA-256 `417cc92b33d7ec1da311be5c3ee0217f2506d9dd270ecbee095e5229b579c998`；只规范归档末尾换行。
