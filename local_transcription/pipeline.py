"""end to end pipeline: normalize, diarize, transcribe, merge, match, render.

the command line scripts and the gui are thin wrappers around the functions here. every
meeting is registered in the library, and transcripts are always rendered from the current
names of the people in it, so renames and merges reach every past transcript.
"""

import difflib
import functools
import io
import json
import os
import re
import threading
from datetime import datetime
from pathlib import Path
from urllib.parse import quote, unquote

import numpy as np
import pandas as pd

from local_transcription import asr, audio, diarize, echo, embed, match, library, mentions, merge, notes, paths, render, settings, templates, topics, vocab
from local_transcription.files import atomic_write_bytes, atomic_write_text, meeting_lock

# config
OUTPUT_DIR = paths.OUTPUT_DIR
ORIGINAL_NOTE = "note_original.md"
# exactly what was last sent to or loaded from obsidian, to tell which side changed since
SENT_NOTE = "note_sent.md"
# names an imported meeting's obsidian note suggests for each speaker, see plaud.py
NOTE_NAMES = "note_names.json"
PLAYBACK_WAVS = ["audio_16k.wav", "mic_16k.wav", "remote_16k.wav"]
# clips load in parallel, so only one request rebuilds a meeting's audio
_audio_lock = threading.Lock()
SAMPLE_CHARS = 160
# in split mode the mic channel is one known person and gets this speaker id
MIC_SPEAKER = "MIC"
DEFAULT_OWNER = "Me"
# fewer mic words than this (a stray "um") means the owner did not take part
MIC_MIN_WORDS = 5
# statuses that need no review. skipped speakers are left unnamed on purpose
RESOLVED = ["matched", "confirmed", "mic", "skipped"]
# review clips: up to this many per speaker, each this long at most, spread over the meeting
CLIP_COUNT = 3
CLIP_MIN_S = 2.0
CLIP_MAX_S = 8.0
CLIP_SPACING_S = 60.0
# words shown for a clip when the transcript has no word timings, about CLIP_MAX_S of speech
CLIP_WORDS = 20


# helpers
def _log(progress, message):
    if progress:
        progress(message)


def _write_json(path, value):
    atomic_write_text(path, json.dumps(value, indent=2))


def _write_csv(path, table):
    atomic_write_text(path, table.to_csv(index=False))


def _npz_bytes(vectors):
    buffer = io.BytesIO()
    np.savez(buffer, **vectors)
    return buffer.getvalue()


def _locked(fn):
    """hold the meeting's lock for a read-change-write of its files. the folder is the first
    argument."""
    @functools.wraps(fn)
    def wrapper(out_dir, *args, **kwargs):
        with meeting_lock(Path(out_dir).name):
            return fn(out_dir, *args, **kwargs)
    return wrapper


def check_meeting_id(meeting_id):
    """raise ValueError for a meeting id that isn't a plain folder name inside the library, so
    a request can't reach files outside it. returns the meeting's folder."""
    meeting_id = str(meeting_id)
    if (not meeting_id or meeting_id in (".", "..") or "/" in meeting_id or "\\" in meeting_id
            or "\0" in meeting_id or Path(meeting_id).is_absolute()):
        raise ValueError(f"{meeting_id!r} isn't a meeting")
    out_dir = OUTPUT_DIR / meeting_id
    if out_dir.resolve().parent != OUTPUT_DIR.resolve():
        raise ValueError(f"{meeting_id!r} isn't a meeting")
    return out_dir


def display_names(speakers, segments):
    """{speaker: name}, numbering unknown speakers in order of first appearance."""
    known = {s: n for s, n in zip(speakers["speaker"], speakers["name"]) if isinstance(n, str) and n}
    names, unknown = {}, 0
    for speaker in dict.fromkeys(segments["speaker"]):
        if speaker in known:
            names[speaker] = known[speaker]
        else:
            unknown += 1
            names[speaker] = f"Unknown {unknown}"
    return names


def speaker_samples(segments):
    # longest segment per speaker so the review file shows something recognizable
    seg = segments.assign(seconds=segments["end"] - segments["start"])
    longest = seg.loc[seg.groupby("speaker")["seconds"].idxmax()]
    return longest.set_index("speaker")[["start", "text"]]


def link_people(speakers):
    """fill person_id from names where it is missing, and names from the library where a
    person_id exists, so renames in the library flow into the transcript."""
    speakers = speakers.copy()
    if "person_id" not in speakers:
        speakers["person_id"] = None
    current = library.person_names()
    for i, row in speakers.iterrows():
        person_id, name = row["person_id"], row["name"]
        if isinstance(person_id, str) and person_id in current:
            speakers.at[i, "name"] = current[person_id]
        elif isinstance(name, str) and name:
            speakers.at[i, "person_id"] = library.find_person(name)
    return speakers


def meeting_status(speakers):
    return "done" if speakers["status"].isin(RESOLVED).all() else "needs review"


def write_outputs(out_dir, segments, speakers, meta, write_run=False):
    """render every output file from segments and speakers, and register the meeting.
    this is the single place outputs are written, so filing elsewhere can hook in here.
    write_run saves meta as run.json once the other files are in place, for a new run."""
    speakers = link_people(speakers)
    names = display_names(speakers, segments)
    records = segments.assign(name=segments["speaker"].map(names))
    records = records[["speaker", "name", "start", "end", "text"]]
    _write_json(out_dir / "segments.json", records.to_dict("records"))
    title, date = render.title_and_date(meta["source"])
    filled = {**meta, "title": meta.get("title") or title, "date": meta.get("date") or date}
    markdown = render.render_markdown(segments, names, filled["source"], filled["title"], filled["date"])
    atomic_write_text(out_dir / "transcript.md", markdown)
    _write_csv(out_dir / "speakers.csv", speakers)
    if write_run:
        # last of the meeting's files, so a folder with run.json always has the rest
        _write_json(out_dir / "run.json", meta)
    meta = filled
    minutes = round(float(segments["end"].max()) / 60, 1) if len(segments) else None
    library.save_meeting(out_dir.name, meta, speakers, meeting_status(speakers), minutes)
    render_note_file(out_dir, meta, segments, speakers)
    review = out_dir / "review.csv"
    if meeting_status(speakers) == "done":
        review.unlink(missing_ok=True)
    else:
        write_review(out_dir, speakers, segments)
    return names


def write_review(out_dir, speakers, segments):
    samples = speaker_samples(segments)
    review = speakers[["speaker", "status", "score", "best_name", "best_score",
                       "second_name", "second_score", "minutes"]].copy()
    review.insert(1, "label", review["speaker"].map(display_names(speakers, segments)))
    review["sample_at"] = review["speaker"].map(samples["start"]).map(render.fmt_time)
    review["sample_text"] = review["speaker"].map(samples["text"]).str.slice(0, SAMPLE_CHARS)
    # fill in or correct this column, then run scripts/confirm.py
    review["name"] = speakers["name"].fillna("")
    path = out_dir / "review.csv"
    _write_csv(path, review)
    return path


def load_run(out_dir):
    out_dir = Path(out_dir)
    meta = json.loads((out_dir / "run.json").read_text())
    segments = pd.DataFrame(json.loads((out_dir / "segments.json").read_text()))
    speakers = pd.read_csv(out_dir / "speakers.csv",
                           dtype={"name": str, "entry_id": str, "person_id": str, "status": str})
    if "person_id" not in speakers:
        speakers["person_id"] = None
    vectors = dict(np.load(out_dir / "speaker_embeddings.npz"))
    return meta, segments, speakers, vectors


def meeting_dir(meeting_id):
    out_dir = check_meeting_id(meeting_id)
    if not (out_dir / "run.json").exists():
        raise ValueError(f"no processed meeting named {meeting_id}")
    return out_dir


def source_path(meta):
    """the original recording, stored relative to the library. older runs stored its full
    path, in the project folder's data/ before the library moved out of it."""
    source = Path(meta["source"])
    if not source.is_absolute():
        return OUTPUT_DIR.parent / source
    if not source.exists() and source.is_relative_to(paths.OLD_DATA_DIR):
        return paths.DATA_DIR / source.relative_to(paths.OLD_DATA_DIR)
    return source


def ensure_audio(out_dir, meta=None):
    """the playback wavs are dropped once a note is sent, rebuild them from the original
    recording when something needs them again. takes a few seconds."""
    out_dir = Path(out_dir)
    meta = meta or json.loads((out_dir / "run.json").read_text())
    wav = out_dir / "audio_16k.wav"
    split_files = [out_dir / "mic_16k.wav", out_dir / "remote_16k.wav"] if meta.get("split") else []
    with _audio_lock:
        if wav.exists() and all(f.exists() for f in split_files):
            return wav
        source = source_path(meta)
        if not source.exists():
            raise ValueError(f"the original recording is missing ({source.name}), so the audio cannot be rebuilt")
        mic_channel = meta.get("mic_channel") or 0
        missing = [f for f in [wav, *split_files] if not f.exists()]
        # write beside the targets and swap in, so a reader never sees half a file
        partial = {f: f.with_name(f.stem + ".partial.wav") for f in missing}
        channels = {mic_channel: split_files[0], 1 - mic_channel: split_files[1]} if split_files else {}
        channel_files = {channel: partial[f] for channel, f in channels.items() if f in partial}
        if wav in partial:
            # one decode of the recording for the mix and both channels
            audio.prepare(source, partial[wav], None, channel_files)
        else:
            for channel, path in channel_files.items():
                audio.extract_channel(source, path, channel)
        for target in missing:
            partial[target].replace(target)
    return wav


def drop_audio(out_dir):
    """delete the playback wavs. they can be rebuilt from the original recording."""
    freed = 0
    for name in PLAYBACK_WAVS:
        path = Path(out_dir) / name
        if path.exists():
            freed += path.stat().st_size
            path.unlink()
    return freed


def rename_source(out_dir):
    """rename the original recording in data/ to match the meeting's folder, so it is easy
    to find next to its note. returns the new path."""
    out_dir = Path(out_dir)
    with meeting_lock(out_dir.name):
        return _rename_source(out_dir)


def _rename_source(out_dir):
    meta = json.loads((out_dir / "run.json").read_text())
    source = source_path(meta)
    if not source.exists():
        return None
    target, n = source.with_name(out_dir.name + source.suffix.lower()), 2
    while target.exists() and target.resolve() != source.resolve():
        target = source.with_name(f"{out_dir.name} ({n}){source.suffix.lower()}")
        n += 1
    if target == source:
        return source
    # pin the title and date first, since both were read from the old file name
    title, date = meeting_title(meta)
    source.rename(target)
    stored = Path(meta["source"])
    meta.update(title=title, date=date,
                source=str(target if stored.is_absolute() else target.relative_to(OUTPUT_DIR.parent)))
    _write_json(out_dir / "run.json", meta)
    library.rename_source_file(out_dir.name, target.name)
    return target


def speaker_audio(out_dir, meta, speaker):
    """the cleanest wav for one speaker: their own channel in split mode, else the mix."""
    ensure_audio(out_dir, meta)
    if meta.get("split"):
        wav = out_dir / ("mic_16k.wav" if speaker == MIC_SPEAKER else "remote_16k.wav")
        if wav.exists():
            return wav
    return out_dir / "audio_16k.wav"


# main
def run(source, threshold=match.THRESHOLD, num_speakers=None, min_speakers=diarize.MIN_SPEAKERS,
        max_speakers=diarize.MAX_SPEAKERS, title=None, source_type="other", language=None,
        split="auto", mic_channel=0, owner=None, out_dir=None, transcript=None, progress=print, info=None):
    """process one recording. returns (output folder, speakers dataframe, review path or None).

    split: "auto" uses split mode for stereo files whose channels hold unrelated sources,
    "on" forces it, "off" always downmixes. in split mode mic_channel is the owner's mic and
    the other channel is everyone else. out_dir defaults to outputs/<file name>, a re-run of
    a meeting whose folder was renamed passes its folder. transcript replaces transcription
    for a recording whose transcript already exists: a function from the speaker turns to
    segments (speaker, start, end, text). info is audio.analyze's result for the source, when
    it was already analysed, so it isn't read twice."""
    source = Path(source)
    out_dir = Path(out_dir) if out_dir else OUTPUT_DIR / source.stem
    out_dir.mkdir(parents=True, exist_ok=True)
    wav = out_dir / "audio_16k.wav"
    owner = owner or DEFAULT_OWNER

    _log(progress, "analyzing audio")
    info = info or audio.analyze(source)
    use_split = split == "on" or (split == "auto" and audio.is_split(info))
    if use_split and info["channels"] != 2:
        raise ValueError(f"split mode needs a stereo file, {source.name} has {info['channels']} channels")
    # the downmix is kept for playback and is what gets processed outside split mode. in split
    # mode each channel is written in the same pass, so the recording is decoded once
    mic_wav, call_wav = out_dir / "mic_16k.wav", out_dir / "remote_16k.wav"
    if use_split:
        info = audio.prepare(source, wav, info, {mic_channel: mic_wav, 1 - mic_channel: call_wav})
    else:
        info = audio.normalize(source, wav, info)
    if use_split:
        levels = ", ".join(f"ch{i} {db:.1f} dB" for i, db in enumerate(info["levels"]))
        _log(progress, f"  {info['duration'] / 60:.1f} min, split mode: ch{mic_channel} is {owner}, "
                       f"ch{1 - mic_channel} is the call (correlation {info['correlation']}, {levels})")
        main_wav = call_wav
        # recorded on speakers, the mic hears the call too, which would be transcribed as the owner
        echo.cancel(mic_wav, main_wav, progress=lambda message: _log(progress, message))
        # the owner is on the mic channel, so the call side has one fewer speaker
        min_speakers, max_speakers = max(1, min_speakers - 1), max(1, max_speakers - 1)
        num_speakers = max(1, num_speakers - 1) if num_speakers else None
    else:
        _log(progress, f"  {info['duration'] / 60:.1f} min, {info['channel_handling']}")
        main_wav = wav

    known = library.load_profiles()
    terms, replacements = vocab.load()
    prompt = vocab.build_prompt(terms, sorted(known))

    _log(progress, "diarizing")
    turns, exclusive, _ = diarize.diarize(main_wav, min_speakers, max_speakers, num_speakers)

    mic_regions = audio.energy_regions(mic_wav) if use_split else []
    if use_split:
        energy, _ = audio.frame_energy(mic_wav)
        _log(progress, f"  {len(mic_regions)} stretches of speech on {owner}'s mic, "
                       f"{sum(e - s for s, e in mic_regions) / 60:.1f} min, loudest {energy.max():.0f} dB "
                       f"(speech counts above {audio.VAD_THRESHOLD_DB:.0f} dB)")
    if transcript is not None:
        # only who spoke when is needed, the words come with the transcript
        detected = language
        if mic_regions:
            mic_turns = pd.DataFrame(mic_regions, columns=["start", "end"]).assign(speaker=MIC_SPEAKER)
            exclusive = pd.concat([exclusive, mic_turns[["speaker", "start", "end"]]], ignore_index=True)
        words = pd.DataFrame(columns=["word", "start", "end", "probability", "speaker"])
        segments = transcript(exclusive)
    else:
        if len(turns) and len(exclusive):
            _log(progress, "transcribing")
            words, detected = asr.transcribe_mlx(main_wav, language=language,
                                                 regions=diarize.speech_regions(turns), prompt=prompt)
            words = merge.assign_words(words, exclusive)
            words = merge.smooth_islands(merge.snap_to_sentences(words))
            segments = merge.words_to_segments(words)
        else:
            # no one heard on the call side. with no regions whisper would take the whole file
            _log(progress, "  no speech found to transcribe")
            words = pd.DataFrame(columns=[*asr.WORD_COLUMNS, "speaker"])
            segments = pd.DataFrame(columns=["speaker", "start", "end", "text"])
            detected = language
        if mic_regions:
            _log(progress, f"transcribing {owner}'s mic")
            mic_words, _ = asr.transcribe_mlx(mic_wav, language=detected, regions=mic_regions, prompt=prompt)
            mic_words["speaker"] = MIC_SPEAKER
            if len(mic_words) < MIC_MIN_WORDS:
                _log(progress, f"  only {len(mic_words)} words on the mic, treating {owner} as absent")
                mic_regions, mic_words = [], mic_words.iloc[0:0]
        if mic_regions:
            words = pd.concat([words, mic_words], ignore_index=True).sort_values("start")
            # segment each channel on its own so crosstalk does not chop turns apart
            segments = pd.concat([segments, merge.words_to_segments(mic_words)], ignore_index=True)
            segments = segments.sort_values("start").reset_index(drop=True)
            mic_turns = pd.DataFrame(mic_regions, columns=["start", "end"]).assign(speaker=MIC_SPEAKER)
            exclusive = pd.concat([exclusive, mic_turns[["speaker", "start", "end"]]], ignore_index=True)
        segments["text"] = segments["text"].map(lambda t: vocab.apply(t, replacements))
    # files are written together at the end, so a failed run doesn't leave a mix of old and new
    words_csv, turns_csv = words.to_csv(index=False), exclusive.to_csv(index=False)

    _log(progress, "matching speakers")
    embedder = embed.Embedder()
    call_turns = exclusive[exclusive["speaker"] != MIC_SPEAKER]
    speaker_info = embedder.speakers(embed.load_audio(main_wav), call_turns)
    vectors = {spk: vec for spk, (vec, _) in speaker_info.items()}
    # the owner cannot be on the call side in split mode
    candidates = {n: p for n, p in known.items() if not (use_split and n == owner)}
    speakers = match.match_speakers(vectors, candidates, threshold)

    if use_split and MIC_SPEAKER in set(segments["speaker"]):
        vector, seconds = embedder.embed_spans(embed.load_audio(mic_wav), mic_regions)
        if vector is not None:
            vectors[MIC_SPEAKER] = vector
            speaker_info[MIC_SPEAKER] = (vector, seconds)
        mic_row = {"speaker": MIC_SPEAKER, "name": owner, "status": "mic", "score": np.nan,
                   "best_name": None, "best_score": np.nan, "second_name": None, "second_score": np.nan}
        speakers = pd.concat([speakers, pd.DataFrame([mic_row])], ignore_index=True)

    talk = exclusive.assign(seconds=exclusive["end"] - exclusive["start"]).groupby("speaker")
    speakers["minutes"] = speakers["speaker"].map(talk["seconds"].sum() / 60).round(1)
    speakers["first_start"] = speakers["speaker"].map(talk["start"].min()).round(2)
    speakers["embedded_s"] = speakers["speaker"].map({s: round(v[1], 1) for s, v in speaker_info.items()})
    speakers["entry_id"] = None
    speakers["person_id"] = None
    # speakers that never got a transcribed word are dropped from the outputs
    speakers = speakers[speakers["speaker"].isin(segments["speaker"])].reset_index(drop=True)

    meta = {"source": paths.relative(source), "title": title, "date": None, "source_type": source_type,
            "threshold": threshold, "language": detected, "prompt": prompt, "split": use_split,
            "mic_channel": mic_channel if use_split else None, "owner": owner if use_split else None}
    with meeting_lock(out_dir.name):
        atomic_write_text(out_dir / "words.csv", words_csv)
        atomic_write_text(out_dir / "turns.csv", turns_csv)
        atomic_write_bytes(out_dir / "speaker_embeddings.npz", _npz_bytes(vectors))
        # a re-run replaces the meeting, so entries the previous run added are stale
        for entry_id in library.all_entries().query("meeting_id == @out_dir.name")["entry_id"]:
            library.remove_entry(entry_id, out_dir.name)
        # run.json goes last, so a folder that has it is a whole meeting
        write_outputs(out_dir, segments, speakers, meta, write_run=True)
    review = out_dir / "review.csv"
    return out_dir, speakers, review if review.exists() else None


@_locked
def apply_names(out_dir, mapping, enroll=True, skip=()):
    """set confirmed names ({speaker: name}), re-render the transcript, and add each confirmed
    speaker's meeting embedding to that person's profile. enroll is True, False, or a set of
    speakers to enroll. speakers in skip are left unnamed and no longer need review."""
    out_dir = Path(out_dir)
    meta, segments, speakers, vectors = load_run(out_dir)
    added = []
    for speaker in [*mapping, *skip]:
        if speaker not in set(speakers["speaker"]):
            raise ValueError(f"{speaker} is not in {out_dir.name}, see speakers.csv")
    for speaker in [*mapping, *skip]:
        row = speakers["speaker"] == speaker
        previous = speakers.loc[row, "entry_id"].iloc[0]
        if isinstance(previous, str) and previous:
            # relabeling a speaker replaces the profile entry it added before
            library.remove_entry(previous, out_dir.name)
            speakers.loc[row, "entry_id"] = None
        if speaker in skip:
            speakers.loc[row, ["name", "person_id", "status"]] = [None, None, "skipped"]
            continue
        name = mapping[speaker].strip()
        speakers.loc[row, "name"] = name
        speakers.loc[row, "person_id"] = library.ensure_person(name)
        if speakers.loc[row, "status"].iloc[0] != "mic":
            speakers.loc[row, "status"] = "confirmed"
        wants = enroll if isinstance(enroll, bool) else speaker in enroll
        if wants and speaker in vectors:
            entry_id = library.add_entry(
                name, vectors[speaker], method="confirm", source_file=Path(meta["source"]).name,
                source_type=meta.get("source_type", "other"),
                seconds=speakers.loc[row, "embedded_s"].iloc[0],
                meeting_id=out_dir.name, speaker=speaker)
            speakers.loc[row, "entry_id"] = entry_id
            added.append((name, entry_id))
    write_outputs(out_dir, segments, speakers, meta)
    return link_people(speakers), added


@_locked
def merge_speakers(out_dir, source, target):
    """fold one diarized speaker into another when diarization split a person in two."""
    out_dir = Path(out_dir)
    meta, segments, speakers, vectors = load_run(out_dir)
    if source == target or not {source, target} <= set(speakers["speaker"]):
        raise ValueError(f"cannot merge {source} into {target}")
    if MIC_SPEAKER in (source, target):
        raise ValueError("the mic channel cannot be merged with a call speaker")
    src = speakers[speakers["speaker"] == source].iloc[0]
    dst_row = speakers["speaker"] == target
    dst = speakers[dst_row].iloc[0]

    # the merged voice is the duration-weighted mean of both
    if source in vectors and target in vectors:
        w_src, w_dst = np.nan_to_num([float(src["embedded_s"]), float(dst["embedded_s"])])
        merged = vectors[source] * w_src + vectors[target] * w_dst
        vectors[target] = embed.normalize(merged if w_src + w_dst else vectors[target])
        speakers.loc[dst_row, "embedded_s"] = round(w_src + w_dst, 1)
    vectors.pop(source, None)
    atomic_write_bytes(out_dir / "speaker_embeddings.npz", _npz_bytes(vectors))
    speakers.loc[dst_row, "minutes"] = round(float(np.nansum([src["minutes"], dst["minutes"]])), 1)
    speakers.loc[dst_row, "first_start"] = min(src["first_start"], dst["first_start"])
    for entry_id in (src["entry_id"], dst["entry_id"]):
        if isinstance(entry_id, str) and entry_id:
            library.remove_entry(entry_id, out_dir.name)
    speakers.loc[dst_row, "entry_id"] = None
    speakers = speakers[speakers["speaker"] != source].reset_index(drop=True)

    segments["speaker"] = segments["speaker"].replace(source, target)
    for name in ("words.csv", "turns.csv"):
        table = pd.read_csv(out_dir / name)
        table["speaker"] = table["speaker"].replace(source, target)
        _write_csv(out_dir / name, table)
    write_outputs(out_dir, segments, speakers, meta)

    # a confirmed target gets its profile entry back with the merged voice
    if isinstance(dst["name"], str) and dst["status"] == "confirmed" and isinstance(dst["entry_id"], str):
        apply_names(out_dir, {target: dst["name"]})
    return target


def rerender(meeting_ids):
    """re-render transcripts after people were renamed or merged in the library."""
    for meeting_id in meeting_ids:
        out_dir = OUTPUT_DIR / meeting_id
        with meeting_lock(meeting_id):
            if (out_dir / "run.json").exists():
                meta, segments, speakers, _ = load_run(out_dir)
                write_outputs(out_dir, segments, speakers, meta)


@_locked
def rename_meeting(out_dir, title):
    """change a meeting's title in the transcript, the note heading, and the library. the
    folder keeps its name so links to it still work."""
    out_dir = Path(out_dir)
    # the date is added in front of the title, so drop one typed at the start
    title = re.sub(r"^\d{4}-\d{2}-\d{2}[\s_-]*", "", title.strip()).strip() or title.strip()
    meta, segments, speakers, _ = load_run(out_dir)
    meta["title"] = title
    _write_json(out_dir / "run.json", meta)
    write_outputs(out_dir, segments, speakers, meta)
    note_path = out_dir / "note.md"
    if note_path.exists() and json.loads((out_dir / "note.json").read_text()).get("edited"):
        # an edited note is otherwise left alone, but its heading follows the meeting's name
        date = meeting_title(meta)[1]
        summary = json.loads((out_dir / "note.json").read_text())
        heading = notes.heading(templates.for_note(summary), date, title) or f"# {date} - {title}"
        text = re.sub(r"^# .*$", lambda _: heading, note_path.read_text(), count=1, flags=re.M)
        atomic_write_text(note_path, text)
    return title


def rename_person(person_id, new_name):
    rerender(library.rename_person(person_id, new_name))


def merge_people(source_id, target_id):
    rerender(library.merge_people(source_id, target_id))


def register_existing():
    """add output folders made before the library existed. safe to run more than once."""
    known = set(library.meetings().get("meeting_id", []))
    added = [d.name for d in library.legacy_meeting_dirs() if d.name not in known]
    rerender(added)
    return added


def clips(out_dir, speaker, count=CLIP_COUNT):
    """short review clips for one speaker: their longest segments, spread over the meeting,
    each cut to at most CLIP_MAX_S, with the words spoken inside the clip."""
    out_dir = Path(out_dir)
    segments = pd.DataFrame(json.loads((out_dir / "segments.json").read_text()))
    mine = segments[segments["speaker"] == speaker]
    mine = mine.assign(seconds=mine["end"] - mine["start"]).sort_values("seconds", ascending=False)
    picked = []
    for spacing in (CLIP_SPACING_S, 0.0):
        for row in mine.itertuples():
            if len(picked) >= count:
                break
            if row.seconds < CLIP_MIN_S and picked:
                break
            if all(abs(row.start - p["start"]) > spacing for p in picked) and \
                    all(row.start != p["start"] for p in picked):
                picked.append({"start": row.start, "end": min(row.end, row.start + CLIP_MAX_S)})
    words = pd.read_csv(out_dir / "words.csv")
    words = words[words["speaker"] == speaker]
    for clip in picked:
        inside = words[(words["start"] >= clip["start"] - 0.05) & (words["end"] <= clip["end"] + 0.05)]
        clip["text"] = "".join(inside["word"].astype(str)).strip()
        if not clip["text"]:
            # a transcript that came without word timings: the start of the line, about as
            # much as fits in the clip
            line = mine[mine["start"] == clip["start"]]["text"]
            clip["text"] = " ".join(str(line.iloc[0]).split()[:CLIP_WORDS]) + "..." if len(line) else ""
        clip["start"], clip["end"] = round(clip["start"], 2), round(clip["end"], 2)
    return sorted(picked, key=lambda c: c["start"])


def suggestions(out_dir, speaker, count=3):
    """closest profiles for one speaker, scored against the library as it is now. a name
    suggested by the meeting's obsidian note comes first."""
    out_dir = Path(out_dir)
    meta, _, _, vectors = load_run(out_dir)
    from_note = []
    note_names = out_dir / NOTE_NAMES
    if note_names.exists() and speaker in (suggested := json.loads(note_names.read_text())):
        from_note = [{"name": suggested[speaker]["name"], "score": suggested[speaker]["share"], "source": "note"}]
    if speaker not in vectors:
        return from_note
    known = library.load_profiles()
    owner = meta.get("owner")
    if meta.get("split") and speaker != MIC_SPEAKER:
        known = {n: p for n, p in known.items() if n != owner}
    scores = sorted(((float(vectors[speaker] @ vec), name) for name, (vec, _) in known.items()
                     if not any(s["name"] == name for s in from_note)), reverse=True)
    return from_note + [{"name": name, "score": round(score, 3)} for score, name in scores[:count]]


# notes
def render_note_file(out_dir, meta, segments, speakers):
    """rewrite note.md from the saved summary, if this meeting has one."""
    path = out_dir / "note.json"
    if not path.exists():
        return None
    summary = json.loads(path.read_text())
    if summary.get("edited"):
        # hand edits win. only the project line follows changes made in the app
        project = library.meeting_project(out_dir.name)
        return set_frontmatter(out_dir / "note.md", {
            "project": notes.wikilink(project) if project else "",
            "transcript": json.dumps(transcript_link(out_dir), ensure_ascii=False)})
    atomic_write_text(out_dir / "note.md", generated_note(out_dir, meta, segments, speakers, summary))
    return out_dir / "note.md"


def generated_note(out_dir, meta, segments, speakers, summary):
    """the note as the app writes it, from the saved summary and current names."""
    title, date = meeting_title(meta)
    text = notes.render_note(summary, date, title, segments, link_people(speakers), summary.get("owner_id"),
                             library.meeting_project(out_dir.name), transcript_link(out_dir))
    # only for notes written with the setting on, so older ones don't change by themselves
    links = mentions.speaker_links(*_people_here(speakers, summary)) if summary.get("link_mentions") else []
    text = mentions.link(text, links + _accepted_links(summary))
    # notes from before there was a topics folder have no topics to write
    return topics.write(text, summary["topics"]) if "topics" in summary else text


def _people_here(speakers, summary):
    """(names of the people on the call without the owner, the owner's name) for a note."""
    names = {s: p["name"] for s, p in notes.speaker_people(link_people(speakers)).items()}
    owner = library.person_names().get(summary.get("owner_id"))
    return [n for n in dict.fromkeys(names.values()) if n != owner], owner


def _accepted_links(summary):
    """the links you approved, under the name each person has now."""
    current = library.person_names()
    return [(current.get(p.get("person_id"), p["name"]), [p["text"]]) for p in summary.get("linked_people") or []]


def mentioned_people(out_dir):
    """people a note talks about without a link, to approve or turn down. see mentions.suggest."""
    out_dir = Path(out_dir)
    path, note_path = out_dir / "note.json", out_dir / "note.md"
    if not settings.link_mentions() or not path.exists() or not note_path.exists():
        return []
    summary = json.loads(path.read_text())
    speakers = load_run(out_dir)[2]
    return mentions.suggest(note_path.read_text(), *_people_here(speakers, summary),
                            dismissed=summary.get("dismissed_people") or [])


@_locked
def answer_mentions(out_dir, link=(), dismiss=()):
    """link the approved people in a note, as [(text, name)], and stop offering the turned down
    ones. only the links change, so hand edits stay."""
    out_dir = Path(out_dir)
    path, note_path = out_dir / "note.json", out_dir / "note.md"
    if not path.exists() or not note_path.exists():
        raise ValueError("this meeting has no note yet")
    known = mentions.everyone()
    accepted = []
    for text, name in link:
        person = known.get(library.fold(name))
        if not person or not text.strip():
            raise ValueError(f"there's no one named {name}")
        accepted.append({"text": text, "name": person["name"], "person_id": library.find_person(person["name"])})
    summary = json.loads(path.read_text())
    names = {p["name"] for p in accepted}
    summary["linked_people"] = [p for p in summary.get("linked_people") or [] if p["name"] not in names] + accepted
    summary["dismissed_people"] = list(dict.fromkeys([*(summary.get("dismissed_people") or []), *dismiss]))
    _write_json(path, summary)
    if accepted:
        text = note_path.read_text()
        atomic_write_text(note_path, mentions.link(text, _accepted_links({"linked_people": accepted})))


def meeting_title(meta):
    """(title, date): the name you gave the meeting, or the one from its file name."""
    title, date = render.title_and_date(meta["source"])
    return meta.get("title") or title, meta.get("date") or date


def transcript_link(out_dir):
    """a wemmick:// link that opens the meeting's transcript in the mac app, or in the iphone
    app, from the note in obsidian. the transcript file itself is outside the vault, where
    obsidian can't open it."""
    return f"wemmick://meeting?id={quote(Path(out_dir).name, safe='')}&tab=transcript"


def set_frontmatter(note_path, values):
    """swap single-line frontmatter fields ({key: yaml value}) in a note, leaving the rest as
    written. used for edited notes and for the vault copy."""
    if not note_path.exists():
        return None
    lines = note_path.read_text().split("\n")
    closing = next((i for i, line in enumerate(lines[1:], 1) if line.strip() == "---"), 0)
    for i in range(1, closing):
        key = lines[i].partition(":")[0]
        if key in values:
            lines[i] = f"{key}: {values[key]}".rstrip()
    atomic_write_text(note_path, "\n".join(lines))
    return note_path


@_locked
def move_meeting(out_dir, name):
    """rename a meeting's output folder, and with it the meeting id in the library. returns the
    new folder. a name another meeting already uses gets a number added."""
    out_dir = Path(out_dir)
    check_meeting_id(name)

    def taken(candidate):
        # another meeting's folder, or its id in the library even if its folder is gone
        if candidate.exists():
            return candidate.resolve() != out_dir.resolve()
        return candidate.name != out_dir.name and library.meeting_exists(candidate.name)

    target, n = OUTPUT_DIR / name, 2
    while taken(target):
        target = OUTPUT_DIR / f"{name} ({n})"
        n += 1
    if target == out_dir:
        return out_dir
    # the library first, in one transaction, then the folder. a folder that can't be renamed
    # puts the library back, so the two never disagree
    library.rename_meeting_id(out_dir.name, target.name)
    try:
        out_dir.rename(target)
    except OSError:
        library.rename_meeting_id(target.name, out_dir.name)
        raise
    meta, segments, speakers, _ = load_run(target)
    render_note_file(target, meta, segments, speakers)
    return target


@_locked
def save_note_edits(out_dir, markdown):
    """keep a hand-edited note. later re-renders leave it alone until the edits are discarded
    or the note is rewritten."""
    out_dir = Path(out_dir)
    path = out_dir / "note.json"
    summary = json.loads(path.read_text())
    original = out_dir / ORIGINAL_NOTE
    if not summary.get("edited") and (out_dir / "note.md").exists() and not original.exists():
        # keep the note as it was before the first edit, so the changes can be shown
        atomic_write_text(original, (out_dir / "note.md").read_text())
    summary["edited"] = datetime.now().isoformat(timespec="seconds")
    atomic_write_text(out_dir / "note.md", markdown)
    _write_json(path, summary)


# note.json fields that are about the note, not its words
NOTE_SETTINGS = {"template", "backend", "model", "created", "owner_id", "edited", "link_mentions", "linked_people",
                 "dismissed_people"}


@_locked
def replace_text(out_dir, find, replace):
    """fix a misheard word or name throughout a meeting, in its transcript and its note,
    matched as vocabulary variants are: whole words, any case. a hand-edited note is changed
    as it stands, so its edits are kept. returns the number of changes in each."""
    out_dir = Path(out_dir)
    if not find.strip():
        raise ValueError("there's nothing to find")
    pattern = vocab.variant_pattern(find)
    counts = {"transcript": 0, "note": 0}

    def sub(text, where):
        if not isinstance(text, str):
            return text
        # a function, so backslashes in the replacement are taken as they are
        text, n = pattern.subn(lambda _: replace, text)
        counts[where] += n
        return text

    def sub_all(value):
        if isinstance(value, dict):
            return {k: v if k in NOTE_SETTINGS else sub_all(v) for k, v in value.items()}
        if isinstance(value, list):
            return [sub_all(v) for v in value]
        return sub(value, "note")

    meta, segments, speakers, _ = load_run(out_dir)
    segments["text"] = segments["text"].map(lambda t: sub(t, "transcript"))
    summary_path, note_path = out_dir / "note.json", out_dir / "note.md"
    if summary_path.exists():
        summary = json.loads(summary_path.read_text())
        if summary.get("edited") and note_path.exists():
            before = counts["note"]
            markdown = sub(note_path.read_text(), "note")
            if counts["note"] != before:
                save_note_edits(out_dir, markdown)
        else:
            _write_json(summary_path, sub_all(summary))
    if counts["transcript"] or counts["note"]:
        write_outputs(out_dir, segments, speakers, meta)
    return counts


@_locked
def discard_note_edits(out_dir):
    """go back to the note as the model wrote it, with current names and project."""
    out_dir = Path(out_dir)
    path = out_dir / "note.json"
    summary = json.loads(path.read_text())
    summary.pop("edited", None)
    _write_json(path, summary)
    (out_dir / ORIGINAL_NOTE).unlink(missing_ok=True)
    meta, segments, speakers, _ = load_run(out_dir)
    return render_note_file(out_dir, meta, segments, speakers)


def _word_parts(old, new):
    """[(text, changed)] for each side of a changed line, marking the words that differ."""
    split = lambda line: re.findall(r"\s+|\w+|[^\w\s]", line)
    a, b = split(old), split(new)
    old_parts, new_parts = [], []
    for op, i1, i2, j1, j2 in difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes():
        if i2 > i1:
            old_parts.append(("".join(a[i1:i2]), op != "equal"))
        if j2 > j1:
            new_parts.append(("".join(b[j1:j2]), op != "equal"))
    return old_parts, new_parts


def note_diff(out_dir, context=3):
    """what changed in a note, as rows of {kind, parts, old, new}. kind is ctx, del, add, or
    gap. a sent note is compared with the obsidian copy. otherwise it is the note before the
    first edit, or a fresh render for notes edited before that copy was kept. returns
    (rows, base)."""
    out_dir = Path(out_dir)
    original = out_dir / ORIGINAL_NOTE
    vault = vault_copy(out_dir)
    if vault and vault.exists():
        before, base = vault.read_text(), "obsidian"
    elif original.exists():
        before, base = original.read_text(), "original"
    else:
        meta, segments, speakers, _ = load_run(out_dir)
        summary = json.loads((out_dir / "note.json").read_text())
        before, base = generated_note(out_dir, meta, segments, speakers, summary), "regenerated"
    a, b = before.splitlines(), (out_dir / "note.md").read_text().splitlines()
    rows = []
    for group in difflib.SequenceMatcher(None, a, b, autojunk=False).get_grouped_opcodes(context):
        if rows or group[0][1] > 0:
            rows.append({"kind": "gap", "old": group[0][1] + 1, "new": group[0][3] + 1})
        for op, i1, i2, j1, j2 in group:
            if op == "equal":
                rows += [{"kind": "ctx", "old": i1 + k + 1, "new": j1 + k + 1, "parts": [(a[i1 + k], False)]}
                         for k in range(i2 - i1)]
                continue
            olds, news = a[i1:i2], b[j1:j2]
            dels, adds = [], []
            for k in range(max(len(olds), len(news))):
                # pair lines up so small edits inside a line show which words changed
                if k < len(olds) and k < len(news):
                    old_parts, new_parts = _word_parts(olds[k], news[k])
                else:
                    old_parts = [(olds[k], False)] if k < len(olds) else None
                    new_parts = [(news[k], False)] if k < len(news) else None
                if old_parts is not None:
                    dels.append({"kind": "del", "old": i1 + k + 1, "parts": old_parts})
                if new_parts is not None:
                    adds.append({"kind": "add", "new": j1 + k + 1, "parts": new_parts})
            rows += dels + adds
    return rows, base


def notes_dir():
    return settings.folder("meeting_notes_dir")[0]


def note_filename(out_dir):
    """'2026-10-15 - Q1 Roadmap Working Group.md', from the note's heading so
    an edited heading is respected."""
    text = (out_dir / "note.md").read_text()
    heading = next((line[2:].strip() for line in text.splitlines() if line.startswith("# ")), "")
    if not heading:
        meta = json.loads((out_dir / "run.json").read_text())
        title, date = render.title_and_date(meta["source"])
        heading = f"{meta.get('date') or date} - {meta.get('title') or title}"
    # characters obsidian or the file system will not take in a name
    return re.sub(r'[\\/:*?"<>|#^\[\]]', "-", heading).strip(" .") + ".md"


class VaultChanged(Exception):
    """the obsidian copy was edited after the app last sent or loaded it."""


def vault_root(folder):
    """the obsidian vault holding a folder, found by its .obsidian settings folder."""
    for parent in [Path(folder), *Path(folder).parents]:
        if (parent / ".obsidian").is_dir():
            return parent
    return None


def relink_vault(root, old, new, folder=None):
    """point [[old]] links anywhere in the vault at [[new]], as obsidian does when a note is
    renamed inside it. keeps a folder path, heading, block or alias after the name. a link
    with a folder path is only changed when the path leads to folder, where the renamed note
    is, so a note of the same name elsewhere keeps its links. returns the number of notes
    changed."""
    link = re.compile(r"(\[\[(?:[^\]|#^\n]*/)?)" + re.escape(old) + r"(?=[\]|#^])")
    try:
        # obsidian takes a full path from the vault's top or the end of one
        folder_parts = Path(folder).resolve().relative_to(Path(root).resolve()).parts if folder else None
    except ValueError:
        folder_parts = None

    def swap(m):
        prefix = [part for part in m.group(1)[2:].split("/") if part]
        if prefix and (folder_parts is None or tuple(prefix) != folder_parts[-len(prefix):]):
            return m.group(0)
        return m.group(1) + new

    changed = 0
    for path in root.rglob("*.md"):
        if ".obsidian" in path.parts or ".trash" in path.parts:
            continue
        try:
            text = path.read_text()
        except (OSError, UnicodeDecodeError):
            continue
        if old not in text:
            continue
        updated = link.sub(swap, text)
        if updated != text:
            atomic_write_text(path, updated)
            changed += 1
    return changed


# the meeting a note's transcript link opens, as in wemmick://meeting?id=...
LINKED_ID = re.compile(r"\w+://meeting\?id=([^&\"'\s]+)")


def note_meeting_id(text):
    """the meeting id named by a note's transcript link in its frontmatter, or None."""
    lines = text.split("\n")
    for line in lines[1:templates.frontmatter_end(lines)]:
        key, _, value = line.partition(":")
        if key.strip() == "transcript":
            found = LINKED_ID.search(value)
            return unquote(found.group(1)) if found else None
    return None


def _meeting_known(meeting_id):
    try:
        out_dir = check_meeting_id(meeting_id)
    except ValueError:
        return False
    return library.meeting_exists(meeting_id) or (out_dir / "run.json").exists()


def _owned_elsewhere(path, meeting_id):
    """whether a vault note belongs to a meeting other than this one: by its transcript link,
    else by another meeting sent to it, else by another meeting with its name."""
    try:
        linked = note_meeting_id(path.read_text())
    except (OSError, UnicodeDecodeError):
        linked = None
    if linked and _meeting_known(linked):
        return linked != meeting_id
    if any(m != meeting_id for m in library.meetings_sent_to(path)):
        return True
    return path.stem != meeting_id and _meeting_known(path.stem)


def vault_copy(out_dir):
    """the note's file in the vault, if it was sent."""
    sent = library.meeting_sent_path(Path(out_dir).name)
    return Path(sent) if sent else None


@_locked
def _mark_edited(out_dir):
    path = out_dir / "note.json"
    summary = json.loads(path.read_text())
    summary["edited"] = summary.get("edited") or datetime.now().isoformat(timespec="seconds")
    _write_json(path, summary)


def frontmatter_project(text):
    """the project a note's frontmatter names, as written by the app or tidied by obsidian:
    project: '[[X]]', project: "[[X]]", project: X, or a one item list under project:. ""
    when it is empty, None when the note has no frontmatter or no project line."""
    lines = text.splitlines()
    if not lines or lines[0].strip() != "---":
        return None
    for i, line in enumerate(lines[1:], 1):
        if line.strip() == "---":
            return None
        key, sep, value = line.partition(":")
        if not sep or key.strip().lower() != "project":
            continue
        value = value.strip()
        if not value and i + 1 < len(lines) and lines[i + 1].lstrip().startswith("- "):
            value = lines[i + 1].lstrip()[2:].strip()
        value = value.strip("\"'").strip()
        # yaml's spellings of no value
        if value.lower() in ("null", "~"):
            return ""
        match = re.match(r"^\[\[([^\]|]+)(?:\|[^\]]*)?\]\]$", value)
        return (match.group(1) if match else value).strip()
    return None


def _project_from_note(out_dir):
    """file the meeting under the project its note names, which may have changed in obsidian.
    read from the app's copy once the two are synced, so a project picked here and not sent
    yet isn't undone by the older note in obsidian."""
    project = frontmatter_project((Path(out_dir) / "note.md").read_text())
    if project is None:
        return
    meeting_id = Path(out_dir).name
    if (library.meeting_project(meeting_id) or "") != project:
        library.set_meeting_project(meeting_id, project)


@_locked
def sync_from_vault(out_dir, force=False):
    """bring a sent note in step with obsidian, and the meeting's project with the note. see
    _sync_note for what it returns."""
    state = _sync_note(out_dir, force)
    if state not in (None, "missing"):
        _project_from_note(out_dir)
    return state


def _sync_note(out_dir, force):
    """keep a sent note's app copy in step with obsidian, which is the master copy once sent.
    returns one of:
      None        never sent
      "missing"   the vault file was moved or deleted
      "same"      the app copy matches obsidian
      "pulled"    obsidian changed, so its version was loaded into the app
      "app-ahead" the app copy has edits obsidian does not have yet
      "conflict"  both changed since the last send, nothing is overwritten
    force loads the obsidian version even over app edits."""
    out_dir = Path(out_dir)
    vault = vault_copy(out_dir)
    note = out_dir / "note.md"
    if not vault or not note.exists():
        return None
    if not vault.exists():
        return "missing"
    vault_text, app_text = vault.read_text(), note.read_text()
    linked = note_meeting_id(vault_text)
    if linked and linked != out_dir.name and _meeting_known(linked):
        # the file now holds another meeting's note, so there's nothing of this one to load
        return "missing"
    baseline = out_dir / SENT_NOTE
    if vault_text == app_text:
        if not baseline.exists():
            atomic_write_text(baseline, vault_text)
        return "same"
    if baseline.exists():
        sent_text = baseline.read_text()
        vault_changed, app_changed = vault_text != sent_text, app_text != sent_text
    else:
        # sent before the app kept a copy, so go by which file was saved last
        vault_changed = True
        app_changed = note.stat().st_mtime > vault.stat().st_mtime
    if force or (vault_changed and not app_changed):
        atomic_write_text(note, vault_text)
        atomic_write_text(baseline, vault_text)
        _mark_edited(out_dir)
        return "pulled"
    return "conflict" if vault_changed else "app-ahead"


@_locked
def send_note(out_dir, replace=False):
    """copy note.md into the obsidian meeting notes folder, rename the output folder to match,
    and move the meeting to the archive. an existing file is only replaced when asked. returns
    (the note written, the meeting's folder)."""
    out_dir = Path(out_dir)
    folder = notes_dir()
    if not folder:
        raise ValueError("choose your Obsidian meeting notes folder in Settings")
    if not folder.is_dir():
        raise ValueError(f"the meeting notes folder does not exist: {folder}")
    if not (out_dir / "note.md").exists():
        raise ValueError("this meeting has no note yet")
    meeting_id = out_dir.name
    previous = vault_copy(out_dir)
    if previous and previous.exists() and _owned_elsewhere(previous, meeting_id):
        # the file this meeting went to now holds another meeting's note, which is left alone
        previous = None
    target = folder / note_filename(out_dir)
    if target.exists() and target != previous and _owned_elsewhere(target, meeting_id):
        # another meeting's note is never replaced, so this one takes the next free name
        stem, n = target.stem, 2
        target = folder / f"{stem} ({n}).md"
        while target.exists() and target != previous:
            n += 1
            target = folder / f"{stem} ({n}).md"
    # a meeting renamed after it was sent moves its note in the vault, so no stale copy is left
    moving = bool(previous and previous.exists() and previous != target)
    if moving and not replace:
        baseline = out_dir / SENT_NOTE
        if not baseline.exists() or previous.read_text() != baseline.read_text():
            raise VaultChanged(previous.name)
    if target.exists() and not replace:
        if not previous or previous != target:
            raise FileExistsError(target.name)
        # sending again over our own file is fine unless it was edited in obsidian
        baseline = out_dir / SENT_NOTE
        if not baseline.exists() or target.read_text() != baseline.read_text():
            raise VaultChanged(target.name)
    # the output folder takes the vault note's name, which also fixes the transcript link
    out_dir = move_meeting(out_dir, target.stem)
    text = (out_dir / "note.md").read_text()
    if moving:
        # a rename keeps the file obsidian knows, then links to the old name follow it
        if target.exists():
            previous.unlink()
        else:
            previous.rename(target)
        root = vault_root(folder)
        if root:
            relink_vault(root, previous.stem, target.stem, previous.parent)
    atomic_write_text(target, text)
    atomic_write_text(out_dir / SENT_NOTE, text)
    # the meeting is finished: name the recording after it and drop the rebuildable wavs
    rename_source(out_dir)
    drop_audio(out_dir)
    library.archive_meeting(out_dir.name, target)
    return target, out_dir


@_locked
def finish_meeting(out_dir):
    """move a meeting to the archive without sending its note anywhere, for anyone who doesn't
    use obsidian. like sending, the folder and recording take the note's name and the playback
    wavs are dropped. a meeting sent before keeps its vault copy. returns the meeting's folder."""
    out_dir = Path(out_dir)
    if not (out_dir / "note.md").exists():
        raise ValueError("this meeting has no note yet")
    out_dir = move_meeting(out_dir, Path(note_filename(out_dir)).stem)
    rename_source(out_dir)
    drop_audio(out_dir)
    library.archive_meeting(out_dir.name, library.meeting_sent_path(out_dir.name))
    return out_dir


def _replace_section(text, heading, lines):
    """swap the body of one "## " section of a note, adding the section when it is missing."""
    rows = text.rstrip("\n").split("\n")
    start = next((i for i, row in enumerate(rows) if row.strip() == heading), None)
    if start is None:
        return "\n".join(rows + ["", heading, ""] + lines) + "\n"
    end = next((i for i in range(start + 1, len(rows)) if rows[i].startswith("## ")), len(rows))
    tail = [""] + rows[end:] if end < len(rows) else []
    return "\n".join(rows[:start + 1] + [""] + lines + tail) + "\n"


@_locked
def set_action_items(out_dir, items):
    """make the note's action items the to-dos sent to things 3, as dicts of title and id.
    a sent note's obsidian copy is updated too when the two were in step. returns the vault
    state from before, as sync_from_vault gives it."""
    out_dir = Path(out_dir)
    # obsidian edits come in first, so they aren't overwritten
    before = sync_from_vault(out_dir)
    path = out_dir / "note.json"
    summary = json.loads(path.read_text())
    summary["things_items"] = items
    _write_json(path, summary)
    if summary.get("edited"):
        note = out_dir / "note.md"
        atomic_write_text(note, _replace_section(note.read_text(), "## Action Items", notes.action_item_lines(summary)))
    else:
        meta, segments, speakers, _ = load_run(out_dir)
        render_note_file(out_dir, meta, segments, speakers)
    if before in ("same", "pulled"):
        text = (out_dir / "note.md").read_text()
        atomic_write_text(vault_copy(out_dir), text)
        atomic_write_text(out_dir / SENT_NOTE, text)
    return before


def write_note(out_dir, backend=None, project=None, owner=None, progress=print, template=None):
    """summarize a meeting into note.md. project is a project name to file it under, or None
    to keep the current one. the owner is whose meeting it is. template is the name of the
    note template to write it in, or None for the one chosen in settings."""
    out_dir = Path(out_dir)
    meta, segments, speakers, _ = load_run(out_dir)
    if not len(segments):
        raise ValueError("No one says anything in this recording, so there's nothing to write a note from")
    speakers = link_people(speakers)
    backend = backend or notes.default_backend()
    owner = owner or meta.get("owner") or settings.owner() or DEFAULT_OWNER
    owner_id = library.find_person(owner)
    date = meta.get("date") or render.title_and_date(meta["source"])[1]
    lines = notes.transcript_lines(segments, speakers)
    attendees = [line[1:line.index("]")] for line in lines]
    terms, _ = vocab.load()

    _log(progress, f"summarizing with the {backend} model")
    summary = notes.summarize(lines, owner, date, list(dict.fromkeys(attendees)), terms,
                              backend=backend, progress=progress,
                              template_name=template or settings.load()["note_template"],
                              topic_names=topics.choices())
    summary["owner_id"] = owner_id
    summary["link_mentions"] = settings.link_mentions()
    with meeting_lock(out_dir.name):
        old = out_dir / "note.json"
        if old.exists() and "things_items" not in summary:
            # to-dos already sent stay linked from the rewritten note
            try:
                before = json.loads(old.read_text())
            except (OSError, ValueError):
                before = {}
            if before.get("things_items"):
                summary["things_items"] = before["things_items"]
            # as do your answers about people it mentions
            for key in ("linked_people", "dismissed_people"):
                if before.get(key):
                    summary[key] = before[key]
            # so do topics you chose, in the app or by editing the note here or in obsidian
            note_path = out_dir / "note.md"
            current = topics.in_note(note_path.read_text()) if note_path.exists() else []
            if before.get("topics_picked") or ("topics" in summary and current != before.get("topics", [])):
                summary.update(topics=current, topics_picked=True)
        _write_json(out_dir / "note.json", summary)
        (out_dir / ORIGINAL_NOTE).unlink(missing_ok=True)
        if project is not None:
            library.set_meeting_project(out_dir.name, project)
        # the transcript may have changed while the note was written
        meta, segments, speakers, _ = load_run(out_dir)
        return render_note_file(out_dir, {**meta, "date": date}, segments, speakers)


@_locked
def set_project(out_dir, project):
    """file a meeting under a project (blank clears it) and refresh its note."""
    out_dir = Path(out_dir)
    library.set_meeting_project(out_dir.name, project)
    meta, segments, speakers, _ = load_run(out_dir)
    return render_note_file(out_dir, meta, segments, speakers)


@_locked
def set_topics(out_dir, names):
    """set a note's topics to names, each a choice from the topics folder or already on the
    note, and refresh the note. returns them."""
    out_dir = Path(out_dir)
    path, note_path = out_dir / "note.json", out_dir / "note.md"
    if not path.exists() or not note_path.exists():
        raise ValueError("this meeting has no note yet")
    text = note_path.read_text()
    known = {n.lower(): n for n in topics.choices() + topics.in_note(text)}
    unknown = [n for n in names if n.strip().lower() not in known]
    if unknown:
        raise ValueError(f"there's no topic named {unknown[0]}")
    chosen = list(dict.fromkeys(known[n.strip().lower()] for n in names))
    summary = json.loads(path.read_text())
    summary.update(topics=chosen, topics_picked=True)
    _write_json(path, summary)
    # only the topics change, so hand edits stay
    atomic_write_text(note_path, topics.write(text, chosen))
    return chosen


def rerender_people(person_ids):
    """refresh transcripts and notes after a person's team or organization changed."""
    rerender(sorted({m for p in person_ids for m in library.meetings_for_person(p)}))
