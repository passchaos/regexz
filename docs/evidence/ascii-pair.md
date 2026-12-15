# Native mandatory ASCII pair prefilter

Based on `e92a733`. Native Pike search optionally derives two mandatory adjacent
ASCII consumers through the unique save/assertion prefix. Empty starts, splits,
optional paths, loops, unknown opcodes, non-ASCII consumers and inexact masks
retain the existing first-byte filter. FirstFilter supplies exact 16/32-lane
membership masks; scalar tails check both bytes. Assertions and captures run on
original input at each surviving candidate. Full and partial matching keep the
original anchored execution path.

The optional owned plan is allocated only for eligible native programs. Default
legacy workspaces add no plan allocation. Initialization failures release earlier
storage; deinitialization owns the plan. No execution or compilation limits change.

## Verification

Zig 0.16.0, serial `-j1`, native target: focused 6/6, Debug 521/521 and
ReleaseFast 521/521 passed. Four new blocks cover complete 4 MiB absence with
zero start threads/closures, all 25 whitespace pairs, vector/tail offsets,
nonzero starts, captures versus a disabled-plan workspace, source and word
predicates, full/partial equivalence and allocation failures. Zgrep's consuming
build passed both levels of 361 library/28 CLI tests and all eight matrices
(10033 cases), with binary/source identities checked separately.

Final fixed-CPU performance evidence belongs to zgrep's ascii-pair validation
record. Historical negative samples remain there; this optimization does not
claim complete Rust syntax limits, cold-cache or foreign-runtime parity.

## Logs

- [ascii-pair-focused.log](ascii-pair-focused.log): original 175 bytes, SHA-256 `8eaddb91ca8ba34e6e9136a0d6cbba6ce2744717b17773ca5b6e51c9e1b611e8`. Trailing newlines alone are normalized.
- [ascii-pair-debug.log](ascii-pair-debug.log): original 181 bytes, SHA-256 `041586ce65428807e4caeec769425a62d54cb6f2d66f2a8fbdd0ef55a904db15`. Trailing newlines alone are normalized.
- [ascii-pair-release.log](ascii-pair-release.log): original 182 bytes, SHA-256 `97d82319373ac52c5dfae17b2ecab17d13362edeb414426c295ed22e600b22c9`. Trailing newlines alone are normalized.
