"""topics a meeting is about, picked from a folder of topic notes in obsidian. optional: with
no topics folder in settings (or TOPICS_DIR in .env), none of this runs.

the names of the notes in the folder are the only choices. the model that writes the note
suggests from them, and you change them in the app. they're kept in the note's frontmatter as
a list of links under topics:, whatever template the note uses.
"""

import json
import re

import yaml

from local_transcription import projects, settings, templates

# config
PROPERTY = "topics"
# the key the model answers under. keys made from headings never start with an underscore
MODEL_KEY = "_topics"
MAX_SUGGESTED = 3
# in a folder that marks its topic notes with this type, only those are choices
TYPE_KEY, TOPIC_TYPE = "type", "topic"


# helpers
def _wikilink(name):
    return "'[[" + name.replace("'", "''") + "]]'"


def _name(value):
    """'[[folder/Budget|the budget]]' to 'Budget'."""
    text = str(value or "").strip()
    found = re.match(r"^\[\[([^\]|#]+)[^\]]*\]\]$", text)
    return (found.group(1).split("/")[-1] if found else text).strip()


def _unique(names):
    found = {}
    for name in names:
        if name:
            found.setdefault(name.lower(), name)
    return list(found.values())


def _span(rows, key):
    """the lines a frontmatter property takes up, as (start, end), or None."""
    end = templates.frontmatter_end(rows)
    start = next((i for i in range(1, end) if rows[i].partition(":")[0].strip() == key
                  and rows[i][:1] not in (" ", "\t", "-")), None)
    if start is None:
        return None
    stop = start + 1
    while stop < end and rows[stop][:1] in (" ", "\t", "-"):
        stop += 1
    return start, stop


# main
def folder():
    return settings.folder("topics_dir")[0]


def enabled():
    return folder() is not None


def choices():
    """the topic names to pick from, a to z. empty when there's no folder."""
    where = folder()
    if not where or not where.is_dir():
        return []
    notes = [p for p in where.glob("*.md") if not p.name.startswith(".")]
    marked = [p for p in notes if (projects._field(p, TYPE_KEY) or "").lower() == TOPIC_TYPE]
    return sorted((p.stem for p in marked or notes), key=str.lower)


def prompt(names):
    """the line that asks the model for topics."""
    return (f'"{MODEL_KEY}": a list of zero to {MAX_SUGGESTED} names from this list, copied exactly: '
            f"{json.dumps(names, ensure_ascii=False)}. Choose one only when it is a main subject of the meeting, "
            "not when it is only mentioned. An empty list is a good answer when none fits.")


def pick(answer, names):
    """the model's answer, keeping only names from the list."""
    known = {n.lower(): n for n in names}
    found = [known.get(_name(a).lower()) for a in (answer if isinstance(answer, list) else [answer])]
    return _unique([f for f in found if f])[:MAX_SUGGESTED]


def in_note(text):
    """the topics a note's frontmatter has, however obsidian wrote the list."""
    rows = text.split("\n")
    span = _span(rows, PROPERTY)
    if not span:
        return []
    try:
        value = yaml.safe_load("\n".join(rows[span[0]:span[1]]))[PROPERTY]
    except (yaml.YAMLError, KeyError, TypeError):
        return []
    # an unquoted [[X]] is a list in a list to yaml
    if isinstance(value, list) and len(value) == 1 and isinstance(value[0], list):
        value = value[0]
    return _unique([_name(v) for v in (value if isinstance(value, list) else [value])])


def write(text, names):
    """the note with its topics property set, added after project when it has none. a note with
    no frontmatter is left as it is."""
    rows = text.split("\n")
    end = templates.frontmatter_end(rows)
    if not end:
        return text
    lines = [f"{PROPERTY}:"] + [f"- {_wikilink(n)}" for n in names]
    span = _span(rows, PROPERTY)
    if not span:
        after = _span(rows, "project")
        at = after[1] if after else end
        span = (at, at)
    return "\n".join(rows[:span[0]] + lines + rows[span[1]:])
