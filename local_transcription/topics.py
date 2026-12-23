"""topics a meeting is about, picked from a folder of topic notes in obsidian. optional: with
no topics folder in settings (or TOPICS_DIR in .env), none of this runs.

the names of the notes in the folder are the only choices. the model that writes the note
suggests from them, and you change them in the app. they're kept in the note's frontmatter as
a list of links under topics:, whatever template the note uses.
"""

import json
import re
from pathlib import Path

import yaml

from local_transcription import library, paths, projects, settings, templates, vaultnotes
from local_transcription.files import atomic_write_text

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


def _notes():
    """every note in the folder, and the ones marked as topics."""
    where = folder()
    if not where or not where.is_dir():
        return [], []
    notes = [p for p in where.glob("*.md") if not p.name.startswith(".")]
    return notes, [p for p in notes if (projects._field(p, TYPE_KEY) or "").lower() == TOPIC_TYPE]


def choices():
    """the topic names to pick from, a to z. empty when there's no folder."""
    notes, marked = _notes()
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


def of_projects():
    """{project name: its topics} for every note in the project index."""
    where = projects.index_dir()
    if not where or not where.is_dir():
        return {}
    return {p.stem: in_note(p.read_text(encoding="utf-8", errors="replace"))
            for p in where.glob("*.md") if not p.name.startswith(".")}


def set_project(name, names):
    """set the topics in a project's note, each a choice from the topics folder or already on
    the note. every other line stays as it is. returns them."""
    path = vaultnotes.find(projects.index_dir(), name)
    if not path:
        raise ValueError(f"{name} has no note in your project index")
    # bytes, so line endings stay as they are
    text = path.read_bytes().decode("utf-8")
    chosen = known(names, in_note(text))
    atomic_write_text(path, vaultnotes.set_links(text, PROPERTY, chosen))
    return chosen


def known(names, already=()):
    """names as the topics folder spells them, or ValueError for one that isn't there."""
    spelled = {n.strip().lower(): n for n in [*choices(), *already]}
    unknown = [n for n in names if n.strip().lower() not in spelled]
    if unknown:
        raise ValueError(f"there's no topic named {unknown[0]}")
    return _unique([spelled[n.strip().lower()] for n in names])


def with_meetings():
    """[{name, meetings}] for every topic, with the ids of the meetings whose note has it. a
    sent note is read from the vault, where its topics may have changed since."""
    found = {vaultnotes.key(name): {"name": name, "meetings": []} for name in choices()}
    if not found:
        return []
    for row in library.meetings().to_dict("records"):
        sent = row.get("sent_path")
        places = ([Path(sent)] if isinstance(sent, str) and sent else []) + [paths.OUTPUT_DIR / row["meeting_id"] / "note.md"]
        note = next((p for p in places if p.is_file()), None)
        if not note:
            continue
        for name in in_note(note.read_text(encoding="utf-8", errors="replace")):
            if vaultnotes.key(name) in found:
                found[vaultnotes.key(name)]["meetings"].append(row["meeting_id"])
    return list(found.values())


def create(name):
    """make a topic's note, laid out like the others in the folder. returns its name."""
    where = folder()
    if not where or not where.is_dir():
        raise ValueError("choose your topics folder in Settings")
    name = vaultnotes.clean_name(name)
    notes, marked = _notes()
    # in a folder that doesn't mark its topics, one marked note would hide all the others
    head = "---\ntype: Topic\n---\n" if marked or not notes else ""
    # a base in the folder is the table the topic notes show their meetings with
    bases = [p for p in where.glob("*.base") if not p.name.startswith(".")]
    table = f"\n![[{bases[0].name}]]\n" if len(bases) == 1 else ""
    return vaultnotes.create(where, name, f"{head}# {name}\n{table}").stem
