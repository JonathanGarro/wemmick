"""project names from an obsidian project index, one note per project. optional: without one,
the project picker offers the projects typed into the app.

the folder is chosen in settings, or PROJECT_INDEX_DIR in .env. only the status and "things
project" lines of each note's frontmatter are read. the projects page can also make a note and
change a status, and nothing else in a note is changed. projects with an active status are
listed first.
"""

import datetime
import re

from local_transcription import library, settings, vaultnotes
from local_transcription.files import atomic_write_text

# config
# the property a project's status is read from, the first of these a note has
STATUS_KEYS = ("project status", "status")
# statuses listed first, in any case
ACTIVE_STATUSES = {"in-progress", "in progress", "active", "current"}
# the statuses to pick from, along with any others the notes use
STATUSES = ("In-Progress", "On-Hold", "Completed")
# a new project's note when no template is chosen in settings
NEW_NOTE = "---\nstart:\nproject status:\n---\n# {{title}}\n\n## Purpose\n\n## Notes\n"
# a charter's link to its things 3 project, such as things:///show?id=5rg4Dyv6CNpxh1jf3QbqET
THINGS_KEY = "things project"
THINGS_ID = re.compile(r"[?&]id=([A-Za-z0-9]+)")


# helpers
def index_dir():
    return settings.folder("project_index_dir")[0]


def _field(path, wanted):
    """one frontmatter value, or None if the note has none."""
    with path.open(encoding="utf-8", errors="replace") as f:
        if f.readline().strip() != "---":
            return None
        for line in f:
            if line.strip() == "---":
                return None
            key, _, value = line.partition(":")
            if key.strip().lower() == wanted:
                return value.strip().strip("\"'") or None
    return None


def _status(path):
    return next((value for key in STATUS_KEYS if (value := _field(path, key))), None)


def _active(project):
    return (project["status"] or "").strip().lower() in ACTIVE_STATUSES


# main
def index_projects():
    """[{name, status}] for every note in the project index. empty if it is not set up."""
    folder = index_dir()
    if not folder or not folder.is_dir():
        return []
    return [{"name": path.stem, "status": _status(path)} for path in folder.glob("*.md")
            if not path.name.startswith(".")]


def things_project_id(name):
    """the things 3 project id a project's charter links to, or None when the charter is
    missing or has no link."""
    folder = index_dir()
    if not name or not folder or not folder.is_dir():
        return None
    charter = next((p for p in folder.glob("*.md") if p.stem.lower() == name.lower()), None)
    link = _field(charter, THINGS_KEY) if charter else None
    found = THINGS_ID.search(link or "")
    return found.group(1) if found else None


def all_projects():
    """index projects plus any typed into the app, active ones first, then a to z."""
    found = {p["name"].lower(): p for p in index_projects()}
    for name in library.lookup_names("projects"):
        found.setdefault(name.lower(), {"name": name, "status": None})
    return sorted(({**p, "active": _active(p)} for p in found.values()), key=lambda p: (not p["active"], p["name"].lower()))



def statuses():
    """the statuses to pick from: the usual three, spelled the way the notes do, then any others."""
    found = {}
    for project in index_projects():
        if project["status"]:
            found.setdefault(project["status"].lower(), project["status"])
    usual = [found.pop(s.lower(), s) for s in STATUSES]
    return usual + sorted(found.values(), key=str.lower)


def new_note(name, status, today=None):
    """a new project's note, from the template in settings when there is one. a blank start
    date is filled in, and the first heading becomes the name."""
    today = today or datetime.date.today().isoformat()
    template = settings.project_template()
    text = template.read_text(encoding="utf-8") if template else NEW_NOTE
    if "{{title}}" in text:
        text = text.replace("{{title}}", name)
    else:
        # a function, so a backslash in the name isn't read as part of the pattern
        text = re.sub(r"(?m)^# .*$", lambda _: f"# {name}", text, count=1)
    text = text.replace("{{date}}", today)
    head, mark, body = text.partition("\n---")
    if text.startswith("---") and mark:
        head = re.sub(r"(?m)^start:[ \t]*$", f"start: {today}", head, count=1)
        text = head + mark + body
    return vaultnotes.set_line(text, STATUS_KEYS, status)


def _clean_status(status):
    status = " ".join(status.split())
    if not status:
        raise ValueError("choose a status")
    return status


def create(name, status=STATUSES[0]):
    """make a project's note. returns its name."""
    folder = index_dir()
    if not folder or not folder.is_dir():
        raise ValueError("choose your project index folder in Settings")
    name = vaultnotes.clean_name(name)
    return vaultnotes.create(folder, name, new_note(name, _clean_status(status))).stem


def set_status(name, status):
    """change the status line in a project's note, leaving every other line alone."""
    path = vaultnotes.find(index_dir(), name)
    if not path:
        raise ValueError(f"{name} has no note in your project index")
    # bytes, so line endings stay as they are
    text = path.read_bytes().decode("utf-8")
    atomic_write_text(path, vaultnotes.set_line(text, STATUS_KEYS, _clean_status(status)))
