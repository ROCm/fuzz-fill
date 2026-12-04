# Copyright Advanced Micro Devices, Inc.
# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
"""Compiler diagnostics observed on tool stderr.

A successful opt/llc/clang run can still print ``warning:`` lines. Those are
not a coverage result, and a lit test should not ship with them. ``-verify``
tests and ``2>&1 | FileCheck`` runs are the callers' exception: their
diagnostics are the expected output.
"""

from __future__ import annotations

import re
from dataclasses import dataclass

# ``warning:`` at the start of an LLVM diagnostic, or after a clang location
# (``file:line:col: warning:``). Does not match ``warnings:``.
_WARNING_LINE = re.compile(r"(?i)\bwarning:\s*(\S.*)$")
# AMDGPU's no-subarch diagnostic names the triple to switch to.
_REPLACEMENT_TRIPLE = re.compile(r"use the target triple '([^']+)'")

_MAX_WARNING_LINES = 8


@dataclass(frozen=True)
class ToolWarnings:
    """Warning lines from one tool invocation, plus any triple they name."""

    lines: tuple[str, ...]
    replacement_triples: tuple[str, ...]

    @property
    def present(self) -> bool:
        return bool(self.lines)


def parse_tool_warnings(stderr: str) -> ToolWarnings:
    """Return ``warning:`` lines and any replacement triples they name.

    Triples are collected from every warning line. The returned lines are
    capped so a noisy stderr does not flood the model reply.
    """
    lines: list[str] = []
    triples: list[str] = []
    seen_lines: set[str] = set()
    seen_triples: set[str] = set()
    for raw in (stderr or "").splitlines():
        line = raw.strip()
        if not _WARNING_LINE.search(line):
            continue
        if line not in seen_lines:
            seen_lines.add(line)
            lines.append(line)
        for triple in _REPLACEMENT_TRIPLE.findall(line):
            cleaned = triple.strip()
            if cleaned and cleaned not in seen_triples:
                seen_triples.add(cleaned)
                triples.append(cleaned)
    return ToolWarnings(tuple(lines[:_MAX_WARNING_LINES]), tuple(triples))


def warning_reject_message(warns: ToolWarnings) -> str:
    """Tell the model a test that warns cannot be kept, and how to fix a triple."""
    shown = "; ".join(warns.lines)
    message = f"compiler printed warnings; a test must not warn: {shown}"
    if warns.replacement_triples:
        triple = warns.replacement_triples[0]
        message += (
            f". Redeclare run_template with -mtriple={triple} and the same "
            "other flags (the style gate allows that triple), then "
            "run_candidate and finalize again."
        )
    else:
        message += (
            ". Change the flags so the tool prints no warning: lines, then run again."
        )
    return message
