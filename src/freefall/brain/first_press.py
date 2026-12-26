"""The first press of a reply, guessed while the planner writes it.

The planner still writes every line, and only its lines run. The first
turn uses word overlap. A later turn needs a newly visible control named
in a follow-up instruction, and the previous step must have been judged
incomplete. The safety gate asks that line's risk question at once
(SafetyGate.prefetch_risk). When the planner's line is that exact line on
the same frame, the gate takes the answer it already has instead of asking
again; any other line is checked as before. So nothing runs, and nothing
asks, differently: the risk answer is only ready sooner. No model is called
for the guess.
"""

from __future__ import annotations

import re

from ..commands import element_name

MAX_CANDIDATES = 24
# Roles a `press #N` presses. A text field only takes focus, which the gate's
# fast path allows without a risk question.
PRESSABLE = {
    "AXButton",
    "AXCheckBox",
    "AXRadioButton",
    "AXMenuItem",
    "AXMenuButton",
    "AXPopUpButton",
    "AXLink",
    "AXDisclosureTriangle",
    "AXTab",
    "AXCell",
    "AXRow",
    "button",
    "link",
    "tab",
    "menuitem",
    "cell",
    "row",
    "checkbox",
    "radio",
}
_WORD = re.compile(r"\w+")
_STOP = {"a", "an", "the", "to", "of", "in", "on", "for", "and", "or", "my", "this", "that", "it", "is", "be"}


def candidates(table) -> list[tuple[int, dict]]:
    """Pressable, enabled, named elements of `table`, in table order (the
    open menu or dialog comes first), at most MAX_CANDIDATES."""
    out = []
    for n, el in table.elements.items():
        if el.get("role") in PRESSABLE and el.get("enabled") is not False and element_name(el):
            out.append((n, el))
            if len(out) == MAX_CANDIDATES:
                break
    return out


def words(text: str) -> set[str]:
    return {w for w in _WORD.findall(text.lower()) if w not in _STOP}


def guess(task: str, cands: list[tuple[int, dict]]) -> int | None:
    """The one candidate whose name shares the most words with the request,
    or None when none shares a word or two share as many."""
    said = words(task)
    scored = sorted(((len(said & words(element_name(el))), n) for n, el in cands), reverse=True)
    if not scored or scored[0][0] == 0 or (len(scored) > 1 and scored[1][0] == scored[0][0]):
        return None
    return scored[0][1]


# "Open the folder and choose Reports", "search, then open the second link".
# A number must be in the label itself. Never infer order from table positions.
_NEXT = re.compile(r"\b(?:then|and)\s+(?:open|choose|select|press|click|pick)\s+(?:on\s+)?", re.I)
_ORDINAL = {
    w: str(i) for i, w in enumerate("first second third fourth fifth sixth seventh eighth ninth tenth".split(), 1)
}


def follow_up(task: str, previous, table) -> int | None:
    """Only a newly visible, unambiguous target named in the last instruction.

    A changed element number is not evidence of a new control. Compare names
    across the two complete tables, even when a menu displaced earlier rows.
    """
    if previous.truncated or table.truncated or table.frame_seq <= previous.frame_seq:
        return None
    if not previous.fits(table.width, table.height):
        return None
    parts = _NEXT.split(task)
    if len(parts) == 1:
        return None
    wanted = {_ORDINAL.get(w, w) for w in words(parts[-1])}
    if not wanted or all(w.isdecimal() for w in wanted):
        return None
    current = candidates(table)
    if len(current) == MAX_CANDIDATES:
        return None  # a tie beyond the candidate budget would be invisible
    matches = [(n, el) for n, el in current if wanted <= words(element_name(el))]
    if len(matches) != 1:
        return None
    n, el = matches[0]
    name = element_name(el).casefold()
    if any(element_name(old).casefold() == name for old in previous.elements.values()):
        return None
    return n
