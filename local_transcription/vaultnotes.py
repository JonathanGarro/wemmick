"""making and changing the project and topic notes in obsidian, for the projects and topics
pages. a new note never replaces one that's there, and a change touches one frontmatter line.
renaming and deleting are left to obsidian, which updates the links to a note as it goes.
"""

import json
import os
import re
import unicodedata

from local_transcription.files import temp_path

# config
# characters obsidian or the mac won't take in a note's name, or that break a link to it
BAD_CHARACTERS = set('/\\:*?"<>|#^[]')
MAX_NAME = 120


# helpers
def key(name):
    """a name as compared, composed first since mac file names can keep accents decomposed."""
    return unicodedata.normalize("NFC", str(name)).strip().casefold()


def clean_name(name):
    """a name for a new note, or ValueError saying what's wrong with it."""
    name = " ".join(unicodedata.normalize("NFC", name).split())
    if not name:
        raise ValueError("type a name first")
    bad = sorted({c for c in name if c in BAD_CHARACTERS or ord(c) < 32})
    if bad:
        raise ValueError(f"a note's name can't have {' '.join(bad)} in it")
    if name.startswith(".") or name.endswith("."):
        raise ValueError("a note's name can't start or end with a period")
    if len(name) > MAX_NAME:
        raise ValueError(f"keep the name under {MAX_NAME} characters")
    return name


def yaml_text(value):
    """a one-line value, quoted only when yaml needs it."""
    plain = re.fullmatch(r"[A-Za-z][\w /().,&'-]*", value) and value.lower() not in (
        "true", "false", "yes", "no", "on", "off", "null", "y", "n")
    return value if plain and value == value.strip() else json.dumps(value, ensure_ascii=False)


# main
def find(folder, name):
    """the note in folder with this name, or None. names are only ever matched against the
    notes there, so one can't lead outside it."""
    if not folder or not folder.is_dir():
        return None
    return next((p for p in folder.glob("*.md") if key(p.stem) == key(name) and not p.name.startswith(".")), None)


def in_vault(folder, name):
    """a note with this name anywhere in the folder's vault, which would make links to it
    unclear, or None."""
    # here rather than above, since the pipeline imports the topics, which import this
    from local_transcription import pipeline
    root = pipeline.vault_root(folder) or folder
    wanted = key(f"{name}.md")
    for where, folders, files in os.walk(root):
        folders[:] = [f for f in folders if not f.startswith(".")]
        found = next((f for f in files if key(f) == wanted), None)
        if found:
            return os.path.relpath(os.path.join(where, found), root)
    return None


def create(folder, name, text):
    """write a new note and return its path. ValueError when the name is taken."""
    taken = in_vault(folder, name)
    if taken:
        raise ValueError(f"your vault already has a note with that name: {taken}")
    path = folder / f"{name}.md"
    tmp = temp_path(path)
    try:
        tmp.write_text(text, encoding="utf-8")
        tmp.chmod(0o644)
        # a link fails when the name is taken, so a note made meanwhile is never replaced
        os.link(tmp, path)
    except FileExistsError:
        raise ValueError(f"there's already a note named {name}") from None
    finally:
        tmp.unlink(missing_ok=True)
    return path


def set_line(text, names, value):
    """the note with one frontmatter property set to a one-line value: the first of names it
    has, else a new line under names[0]. every other line is left as it is."""
    return _set(text, names, [f" {yaml_text(value)}"])


def set_links(text, name, links):
    """the note with one frontmatter property set to a list of links, the way obsidian writes it."""
    return _set(text, (name,), [""] + [f"  - {json.dumps(f'[[{x}]]', ensure_ascii=False)}" for x in links])


def _set(text, names, value):
    """value is what follows the property's colon, then any lines under it."""
    rows = text.split("\n")
    end = next((i for i, row in enumerate(rows[1:], 1) if row.strip() == "---"), 0) if rows[0].strip() == "---" else 0
    if not end:
        return "\n".join(["---", f"{names[0]}:{value[0]}", *value[1:], "---", text])
    for wanted in names:
        for i in range(1, end):
            if rows[i][:1] in (" ", "\t", "-") or rows[i].partition(":")[0].strip().lower() != wanted:
                continue
            stop = i + 1
            while stop < end and rows[stop][:1] in (" ", "\t", "-"):
                stop += 1
            ending = "\r" if rows[i].endswith("\r") else ""
            rows[i:stop] = [f"{rows[i].partition(':')[0]}:{value[0]}{ending}"] + [f"{v}{ending}" for v in value[1:]]
            return "\n".join(rows)
    ending = "\r" if rows[end].endswith("\r") else ""
    rows[end:end] = [f"{names[0]}:{value[0]}{ending}"] + [f"{v}{ending}" for v in value[1:]]
    return "\n".join(rows)
