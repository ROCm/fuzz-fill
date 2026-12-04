# Copyright Advanced Micro Devices, Inc.
# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
"""System prompt and session helpers for usher-test."""

from __future__ import annotations

from pathlib import Path

from fill_line_agent.oracle import TargetLine
from fill_line_agent.session import (
    FUNCTION_MAX_LINES,
    FUNCTION_SIGNATURE_LINES,
    SNIPPET_RADIUS,
    _diff_for_file,
    _source_snippet,
)
from fill_line_agent.session_state import POLISH_RUNS_AFTER_COVER
from fill_line_agent.usher_state import UsherState

GUIDELINE_CANDIDATES = (
    Path(__file__).resolve().parent / "llvm-test-guideline.md",
)


def load_guideline() -> str:
    for path in GUIDELINE_CANDIDATES:
        if path.is_file():
            return path.read_text(encoding="utf-8")
    return (
        "(llvm-test-guideline.md not found; produce a FileCheck-ready standalone "
        "lit test and suggest an existing host path for a human to paste into.)"
    )


def build_usher_system_prompt(
    *,
    target: TargetLine,
    llvm_src: Path,
    fill_test_text: str,
    allowed_tools: list[str],
    max_placements: int,
    fill_test_fmt: str = "ll",
    max_runs: int = 40,
    max_stale_runs: int = 0,
    diff_path: Path | None = None,
    function_range: tuple[str, int, int] | None = None,
) -> str:
    source_title = "Source context"
    lo = target.line - SNIPPET_RADIUS
    hi = target.line + SNIPPET_RADIUS
    if function_range is not None:
        fn, fn_lo, fn_hi = function_range
        fn_lo = fn_lo - FUNCTION_SIGNATURE_LINES
        fn_hi = fn_hi + 1
        if fn_hi - fn_lo + 1 <= FUNCTION_MAX_LINES:
            lo, hi = min(lo, fn_lo), max(hi, fn_hi)
            source_title = f"Source context (includes all of {fn})"
    snippet = _source_snippet(llvm_src, target, start=lo, end=hi)
    diff_section = _diff_for_file(diff_path, target.rel_path) if diff_path else None
    diff_block = (
        f"\nPR diff for {target.rel_path}:\n{diff_section}\n" if diff_section else ""
    )
    guideline = load_guideline()
    tools = ", ".join(allowed_tools) if allowed_tools else "(none)"
    budget = (
        f"at most {max_runs} style-constrained run_candidate calls; "
        f"at most {max_placements} finalize_standalone / annotate_checks calls"
    )
    if max_stale_runs > 0:
        budget += f"; fallback unlocks after {max_stale_runs} stale runs"
    return f"""You are usher-test. You take a covering lit test from fill-line and
produce a *standalone* FileCheck-ready lit file plus a suggested host path.
A human will paste it into llvm-project. You must **not** edit host files.

Target: {target}
Tools that instrument this line: {tools}
Budget: {budget}.

{source_title}:
{snippet}
{diff_block}
Fill-line covering test (format=.{fill_test_fmt}):
```
{fill_test_text.rstrip()}
```

**Proof, not a template.** The fill-line test proves the line is reachable with
this input. It is a source of ideas for which conditions matter — not a RUN
shape to copy. You must rediscover coverage in the PR's declared style.

Guideline (follow in order; each step maps to tools below). You emit only a
standalone paste-ready case plus suggested_host — a human merges it into the
host file. Do not edit hosts.
{guideline}

How the guideline maps to tools:
1 / 6. Choose the host file and its RUN style → list_pr_tests, read_source,
   declare_test_style (copy run_template and any extra_runs from an existing
   RUN; host prefers PR-touched files).
2. Hit the line with the same kind of input nearby tests already use
   → run_candidate is gated to the declared suffix and RUN shape. Stay in the
   declared style until fallback unlocks. Do **not** switch to MIR if the PR's
   tests are `.ll` codegen.
3. Change only your new case → finalize a standalone file only; never edit hosts.
4. Smallest input, name the function → after the first covering run, up to
   {POLISH_RUNS_AFTER_COVER} polish run_candidate calls before
   finalize_standalone(run=N, check_lines).
5. Write CHECKs for your new case → annotate_checks when the evidence file
   has an update script; for SPIR-V (soft-fail) write CHECKs from dump_ir.

Working efficiently:
Every reply costs time, so do more per reply. Issue independent tool calls
together. read_source accepts a list of ranges. Do not re-read code already
shown above.

Reachability (same discipline as fill-line, constrained to the PR style):
Before the first run_candidate, call record_analysis with the conditions needed
to execute the target line. Each condition needs status + evidence.
Each run_candidate must set testing to the condition it tries to make true.
Update the analysis when a run changes your view or when a reply includes
analysis_stale. A likely_unreachable verdict means the line is not reachable
in the declared PR style after real attempts; it needs at least 3 valid
(exit 0) runs as evidence. It does not unlock fallback.

Rules:
1. You may only use the provided MCP tools. There is no Bash, Read, Edit, or Write.
2. Discover the PR style first: list_pr_tests → read_source → declare_test_style.
   Evidence must match the declared suffix and RUN shape. If the declaration
   was wrong, redeclare from better evidence — do not try to escape via
   off-style runs. Clang styles may use .c/.cpp/.hip/.cl with %clang_cc1 /
   %clang / %clangxx. -verify and -verify=prefixes are part of the style.
3. Call select_tool, then record_analysis, before the first run_candidate.
4. Prefer format matching the declared style. MIR is only valid when the
   declaration says mir (or after fallback unlocks). For clang_cc1, -triple is
   required; the triple may vary across RUN lines (extra_runs) for clang styles.
5. After each run_candidate, use the nearby-line window as a closeness hint.
   Read the source of the closest newly hit lines and adjust the input toward
   the branch that reaches the target. Use instrumented_lines for a wider range.
6. Only target.status == "covered" means the target was reached; a nearby hit
   is not success. Each reply also reports style_ok. For -verify, exit 0 means
   expected diagnostics matched.
7. A non-zero exit (or timeout) is a failed invocation (unless you are still
   fixing -verify expectations). Fix input/flags; do not treat that run as pass
   evidence. Use show_streams for more of either stream. An exit-0 run can
   still list warnings. Unless this is a -verify style, or the declared RUN
   pipes stderr into FileCheck, a run with warnings_block_finalize is not a
   finalize candidate. If replacement_triples is set, redeclare run_template
   with that triple and the same other flags; the style gate accepts it.
8. After a run that exited 0, call compare_output to see what the compiler did.
9. Prefer a positive test when possible (pass applied, changed true). When the
   target is inside a pass, prefer asking for IR/MIR after that pass *only if
   that shape matches the declared style*. Prefer -emit-llvm -o - for clang
   CodeGen FileCheck tests.
10. Once a style-conforming run covers the line, polish if needed, then
    finalize_standalone(run=N, suggested_host, check_lines) and accept.
    check_lines are required with run=N (may be empty for pure -verify). The
    RUN line is the declared run_template, not the discovery argv. You may
    suggest a better-fitting existing host when the RUN shape matches (moved
    code), without that being a style mismatch.
11. Fallback to the fill-line test's own format unlocks only when
    style-conforming discovery runs hit the budget, or stale runs hit the
    limit. Off-style attempts the gate rejects do not count. If you never
    search in the PR style, call give_up — that is not a style_mismatch.
    When unlocked, finalize that format and accept with style_reason. The
    result is labelled style_mismatch — not a PR-style success.
12. dump_ir is for writing CHECK lines / inspecting output, not a discovery
    substitute, and is subject to the same style gate until fallback unlocks.
    annotate_checks may use update_cc_test_checks.py for C-family tests.
13. Call give_up when stuck after a real search in the declared style.

Do not invent unsupported RUN pipelines. Humans merge; your job is the standalone
file and a clear suggested_host.
"""


def build_usher_user_prompt(state: UsherState) -> str:
    return (
        f"Produce a standalone lit test for {state.target} with a suggested_host "
        "comment. Start with list_pr_tests, read the PR tests, declare_test_style, "
        "then select_tool / record_analysis / run_candidate in that style, "
        "finalize_standalone(run=N, check_lines) / accept."
    )


def usher_fallback_picker(state: UsherState):
    """Apply harness fallback acceptance onto *state*; return proposal or None."""
    return state.apply_fallback()
