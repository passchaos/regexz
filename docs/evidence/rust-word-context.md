# Extended repeat and lookbehind context validation

The extended VM now stops an empty unbounded-repeat iteration through a hidden position slot, using the existing save/trail and choice restoration. It keeps the body alternatives and participating captures. Same-priority nested unbounded repeats are merged only when the inner body is a deterministic single byte or rune without capture or observable side effects; the original atomic body remains intact.

Finite lookbehind scans cache a conservative maximum byte width from final compiled instructions. An explicit graph stack handles long programs. Unknown widths, cycles, references, position restoration and control side effects retain the original scan. The lower bound preserves the original UTF-8 candidate alignment. Non-atomic partial queries retain the full scan to preserve partial evidence from failing starts.

Previous-rune decoding examines at most four preceding bytes and cannot read past the requested offset. A decoded scalar may precede trailing continuation bytes inside that window, matching the bounded reverse-decoding behavior used by the search reference.

Serialization writes format v5 with nullable-repeat guards and reads v4. Width caches are recomputed from the final program and add no serialized fields or opcodes.

The focused Debug and ReleaseFast gates each pass **44/44** tests. Logs: [Debug](rust-word-context-debug.log), [ReleaseFast](rust-word-context-release.log). They include repeat priority/captures and callbacks, strict budgets, allocation rollback, v4/v5 and malformed serialization, Unicode/raw-byte lookbehind alignment, non-atomic partial evidence, long instruction graphs, workspace reuse, and bounded previous-rune decoding. Test expectations include PCRE C API reference cases; zgrep's separate RG16 consumer matrix passes all 2096 regex cases on the same source revision.

Commands, run serially:

```sh
zig build test-lib -Dtest-filter='extended word reverse' \
  -Dtest-filter='lookbehind width' -Dtest-filter='extended nullable' \
  -Dtest-filter=serial -Dtest-filter='non-atomic' -Dtest-filter='extended ' -j1
zig build test-lib -Dtest-filter='extended word reverse' \
  -Dtest-filter='lookbehind width' -Dtest-filter='extended nullable' \
  -Dtest-filter=serial -Dtest-filter='non-atomic' -Dtest-filter='extended ' \
  -Doptimize=ReleaseFast -j1
```

Validation is on Linux with Zig 0.16.0. This record describes the affected VM and serialization paths; it does not claim a full platform runtime matrix.
