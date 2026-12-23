"""links to people in a note's text, for obsidian, on when chosen in settings.

the first mention of each speaker becomes [[Full Name|First]] as the note is written. people
who are only talked about are matched by name to the library and the obsidian people folder,
and offered in the app, since a first name alone may be someone else. nothing here uses a model.

frontmatter, headings, tables, code (which holds the transcript) and existing links are never
touched, and only a person's first mention is linked.
"""

import re

from local_transcription import directory, library

# config
# first names that are also words, months or places, or common in a foundation's notes. a
# speaker with one is offered rather than linked, and anyone else needs their full name
AMBIGUOUS = {"will", "may", "mark", "april", "june", "august", "grant", "grace", "hope", "faith", "joy", "rose",
             "bill", "art", "drew", "chase", "chance", "summer", "autumn", "dawn", "sky", "miles", "penny", "rich",
             "frank", "pat", "sue", "victor", "christian", "destiny", "charity", "justice", "major", "page", "chip",
             "austin", "paris", "sydney", "virginia", "georgia", "jordan", "israel", "india", "china", "kenya",
             "carolina", "dakota", "london", "florence", "madison", "lincoln", "jackson", "houston", "dallas"}
CONTEXT_CHARS = 160
WIKILINK = re.compile(r"\[\[([^\]|#]*)[^\]]*\]\]")
# wikilinks, markdown links, inline code and bare addresses
PROTECTED = re.compile(r"\[\[[^\]]*\]\]|\[[^\]]*\]\([^)]*\)|`[^`]*`|\b[\w+.-]+://\S+")


# helpers
def _lines(text):
    """(offset, line) for each line of a note that may hold a link."""
    rows = text.split("\n")
    closing = next((i for i, r in enumerate(rows[1:], 1) if r.strip() == "---"), 0) if rows[0].strip() == "---" else -1
    fence, offset = None, 0
    for i, row in enumerate(rows):
        start = row.lstrip()
        mark = re.match(r"`{3,}|~{3,}", start)
        if i > closing:
            if fence:
                if mark and start.startswith(fence) and not start.strip(fence[0]).strip():
                    fence = None
            elif mark:
                fence = mark.group(0)
            elif not re.match(r"#{1,6}\s|\|", start):
                yield offset, row
        offset += len(row) + 1


def _find(text, form):
    """(start, end, line) of the first place a name stands on its own, or None. a first name
    followed by another capitalized word is someone's full name, so it isn't a match."""
    pattern = re.compile(rf"(?<![\w@./-]){re.escape(form)}(?![\w@-])")
    for offset, line in _lines(text):
        taken = [m.span() for m in PROTECTED.finditer(line)]
        for m in pattern.finditer(line):
            if any(a < m.end() and m.start() < b for a, b in taken):
                continue
            if " " not in form and re.match(r" [^\W\d_]", line[m.end():]) and line[m.end() + 1].isupper():
                continue
            return offset + m.start(), offset + m.end(), line
    return None


def _linked(text):
    """folded names of everyone a note's text already links to."""
    return {library.fold(m.group(1).split("/")[-1]) for _, line in _lines(text) for m in WIKILINK.finditer(line)}


def _short_forms(person):
    """what someone may be called besides their full name: their first name and aliases."""
    first = person["name"].split()[0] if " " in person["name"] else ""
    return [f for f in dict.fromkeys([first, *person["aliases"]]) if len(f) > 1 and f != person["name"]]


def _by_short_form(people):
    found = {}
    for person in people:
        for form in _short_forms(person):
            found.setdefault(form, []).append(person)
    return found


# main
def everyone():
    """{folded name: {"name", "aliases", "teams"}} for the library and the people folder."""
    found = {library.fold(n): {"name": n, "aliases": [], "teams": []} for n in library.person_names().values()}
    for person in directory.everyone():
        known = found.get(library.fold(person["name"]))
        found[library.fold(person["name"])] = {**person, "name": known["name"] if known else person["name"]}
    return found


def link(text, links):
    """the note with the first mention of each person linked. links is [(name, forms)], forms
    being what to look for. someone already linked is left alone."""
    for name, forms in links:
        if library.fold(name) in _linked(text):
            continue
        spots = [s for s in (_find(text, f) for f in dict.fromkeys([name, *forms])) if s]
        if spots:
            # the earliest, and at the same place the longest
            start, end, _ = min(spots, key=lambda s: (s[0], -s[1]))
            shown = text[start:end]
            text = text[:start] + (f"[[{name}]]" if shown == name else f"[[{name}|{shown}]]") + text[end:]
    return text


def speaker_links(names, owner=None):
    """links for the people on the call, by full name, and by first name or alias where only
    one of them goes by it. the owner is on every note, so isn't linked."""
    known = everyone()
    here = [known.get(library.fold(n), {"name": n, "aliases": [], "teams": []}) for n in dict.fromkeys(names)]
    own = library.fold(owner) if owner else None
    if own and own not in {library.fold(p["name"]) for p in here}:
        here.append(known.get(own, {"name": owner, "aliases": [], "teams": []}))
    shared = _by_short_form(here)
    return [(p["name"], [f for f in _short_forms(p) if len(shared[f]) == 1 and f.lower() not in AMBIGUOUS])
            for p in here if library.fold(p["name"]) != own]


def suggest(text, names, owner=None, dismissed=()):
    """people mentioned but not linked, for the app to ask about, in the order they come up:
    [{"text", "choices", "context"}]. choices are full names, likeliest first. names are the
    people on the call, who win over anyone else with the same first name."""
    known = everyone()
    own = library.fold(owner) if owner else None
    here = {library.fold(n) for n in names}
    for name in [*names, *([owner] if owner else [])]:
        known.setdefault(library.fold(name), {"name": name, "aliases": [], "teams": []})
    teams = {t for key in here for t in known[key]["teams"]}
    # done with: linked already, turned down, or offered below
    done = _linked(text) | {library.fold(d) for d in dismissed}
    found = []

    def offer(form, people):
        spot = _find(text, form)
        if spot:
            found.append((spot, {"text": form, "choices": [p["name"] for p in people], "context": _context(spot, text)}))
            done.update(library.fold(p["name"]) for p in people)

    for key, person in known.items():
        if key != own and key not in done and " " in person["name"]:
            offer(person["name"], [person])
    for form, people in _by_short_form(known.values()).items():
        on_call = [p for p in people if library.fold(p["name"]) in here and library.fold(p["name"]) != own]
        if not on_call and (form.lower() in AMBIGUOUS or any(library.fold(p["name"]) == own for p in people)):
            continue
        people = on_call or people
        if library.fold(form) in done or any(library.fold(p["name"]) in done for p in people):
            continue
        # someone on a team that was on the call is the likelier one
        offer(form, sorted(people, key=lambda p: (not teams & set(p["teams"]), p["name"].lower())))
    return [s for _, s in sorted(found, key=lambda f: f[0][0])]


def _context(spot, text):
    """the words around a mention, to tell who is meant."""
    start, end, line = spot
    at = start - (text.rfind("\n", 0, start) + 1)
    words = re.sub(r"\[\[(?:[^\]|]*\|)?([^\]]*)\]\]", r"\1", line)
    if len(words) > CONTEXT_CHARS:
        left = max(0, at - CONTEXT_CHARS // 2)
        words = ("…" if left else "") + words[left:left + CONTEXT_CHARS].strip() + "…"
    return re.sub(r"^\s*(?:[-*+]|\d+\.)\s+", "", words).strip()
