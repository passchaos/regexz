# Native byte compilation and repeated linear search

This change adds an explicit `Regex.initBridged` adapter for raw byte sets,
Unicode consumers and typed Rust word/line assertions. It reuses the parser,
UTF-8 set automaton and ordered Pike capture storage. The default PCRE entry
point retains its existing strategy selection and v5 writing.

The adapter annotates exact source ranges with `NativeAtom`; no private-use
Unicode value or generated VM opcode identifies an atom. Semantic class unions,
line stripping and singleton byte bans run before byte expansion, with capture
nodes and names retained in the compiled arena. Native v6 records byte mode and
typed assertions. Reading validates the complete native graph, rejects reachable
compiler placeholders and unsupported old assertion aliases, and recomputes the
first-byte filter. Legacy v4/v5 reading and malformed guard tests remain intact.

Native execution uses preallocated DFS frames instead of recursive closures.
It retains leftmost-first priority and captures while advancing every consumer
by one byte. The byte mode bypasses the VM's execution budget and legacy Pike
capture threshold. Caller-owned full matching checks cancellation and deadlines
within execution; allocation failure paths and workspace reuse are tested.

UTF-8 lowering canonicalizes equal suffix transition lists and merges adjacent
ranges with the same target. Repeated Unicode atoms reuse one compact automaton,
including equal range contents stored in different slices. Native compilation
preflights the final instruction/range cost, reserves the projected instruction
array, and checks actual emitted storage. `max_native_program_bytes` is opt-in;
default callers retain 8192 instructions. The byte cap describes conservatively
charged final IR and does not specify total compilation or capture workspace
memory. `lowerWithStats` exposes costs, construction counts and cache hits.

Two general repeated-search costs were also corrected. A successful legal Pike
fallback stays active for later searches in the same workspace instead of
repeatedly exhausting the VM budget; strict, longest and extended policies retain
their behavior. A lazy rune DFA returns only when carried priorities cannot beat
its recorded accept. Cold and cached transitions use the same winner rule.

## Verification

Zig 0.16.0, native target, serial `-j1` gates:

- Focused native/bridge/rune-DFA/nullable gate: 88/88 passed.
- Entire library: Debug 503/503 and ReleaseFast 503/503 passed.
- Continuous 4 MiB input: two complete lazy-match enumerations, exact counts,
  rune work bounded by `2N`, and bounded state construction.
- Native ambiguous captures: byte/thread/closure work scales with input length.
- Default and opt-in IR limits, checked arithmetic, invalid UTF-8 recovery,
  nonzero offsets, capture priority, serialization corruption, expired and
  interrupted budgets, and allocation failures are covered.

Zgrep's consuming adapter additionally runs RG16 byte-output and complete large
input count matrices. Those reports belong to the tested zgrep binary and are
kept in that repository; they are not a claim that every regexz option or every
platform has been validated.

## Logs

- [native-focused.log](native-focused.log): original 176 bytes, SHA-256 `3d51aa123812feb57ce2b6b76f1ead304f1e6ab2f52b03496915cdad68a267cd`. The archived log only normalizes its trailing newline.
- [native-debug.log](native-debug.log): original 180 bytes, SHA-256 `c5c65a36397cd7090587fba31932d42bf94c796279d3a0cb68f5e8fef24902fa`. The archived log only normalizes its trailing newline.
- [native-release.log](native-release.log): original 182 bytes, SHA-256 `27023e194840aeb9b3c56a83bd39a2f35945e1e215d56c1ce0e805877dc2599d`. The archived log only normalizes its trailing newline.
