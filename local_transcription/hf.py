"""the models wemmick downloads from hugging face, and the token the speaker model needs.

two models: whisper, which transcribes, and pyannote's speaker detection, whose embedding
model also matches voices to profiles, and, when notes are written on this mac, the notes
model chosen in settings. each downloads once, from setup or settings, with progress, or the
first time it's used. whisper and the notes model need no token. pyannote's model is gated: the account that owns
the token has to accept its terms on hugging face first. once it's in the cache the token
isn't used again. the token is kept in the macos keychain from settings, like the anthropic
key, and HF_TOKEN in .env works too.
"""

import errno
import os
import shutil
import threading
import time
from pathlib import Path

from local_transcription import keychain, settings

# config
ACCOUNT = "HF_TOKEN"
DIARIZATION_REPO = "pyannote/speaker-diarization-community-1"
TERMS_URL = f"https://hf.co/{DIARIZATION_REPO}"
WHISPER_REPO = "mlx-community/whisper-large-v3-turbo"
# each model, with a file that's only there once it has finished downloading
MODELS = [
    {"repo": WHISPER_REPO, "label": "Transcription", "detail": "Whisper large-v3 turbo", "size": "1.6 GB",
     "check": "weights.safetensors",
     "gated": False},
    {"repo": DIARIZATION_REPO, "label": "Speaker detection", "detail": "pyannote community-1", "size": "34 MB",
     "check": "embedding/pytorch_model.bin", "gated": True},
]
# the files that are only all there once a notes model has finished downloading
NOTES_CHECKS = {
    "mlx-community/Qwen3-30B-A3B-Instruct-2507-4bit": [f"model-0000{i}-of-00004.safetensors" for i in range(1, 5)],
    "mlx-community/Qwen3-4B-Instruct-2507-4bit": ["model.safetensors"],
}
# how often download progress is measured
POLL_S = 0.5
# room left on the disk after a download, so the mac isn't left with none
SPARE_BYTES = 1 * 10 ** 9

_download = {"running": False, "repo": None, "done": 0, "total": 0, "error": None}


# helpers
def _stored():
    return keychain.get(ACCOUNT)


def _cached(model):
    from huggingface_hub import try_to_load_from_cache

    checks = model["check"] if isinstance(model["check"], list) else [model["check"]]
    return all(isinstance(try_to_load_from_cache(model["repo"], check), str) for check in checks)


def _notes_model():
    """the notes model chosen in settings, when notes are written on this mac, else None. a
    model set in .env is left to download when it's first used."""
    if settings.summary_backend() != "local" or os.environ.get("LOCAL_SUMMARY_MODEL"):
        return None
    chosen = settings.LOCAL_MODELS[settings.local_model()]
    if chosen["repo"] not in NOTES_CHECKS:
        return None
    return {"repo": chosen["repo"], "label": "Notes", "detail": chosen["detail"].split(",")[0],
            "size": f"{chosen['bytes'] / 10 ** 9:.1f} GB", "check": NOTES_CHECKS[chosen["repo"]], "gated": False}


def _models():
    return MODELS + [m for m in [_notes_model()] if m]


def _gb(count):
    return f"{count / 10 ** 9:.1f} GB"


def _check_space(model, needed):
    """raises when the disk can't hold what's left of a model's download."""
    from huggingface_hub import constants

    folder = Path(constants.HF_HUB_CACHE)
    while not folder.exists() and folder != folder.parent:
        folder = folder.parent
    free = shutil.disk_usage(folder).free
    if needed + SPARE_BYTES > free:
        raise RuntimeError(f"Not enough disk space for the {model['label'].lower()} model. It needs "
                           f"{_gb(needed + SPARE_BYTES)} free, and this Mac has {_gb(free)}")


def _blob_bytes(repo):
    """bytes in a model's cache folder so far, counting files still downloading."""
    from huggingface_hub import constants

    blobs = Path(constants.HF_HUB_CACHE) / f"models--{repo.replace('/', '--')}" / "blobs"
    return sum(p.stat().st_size for p in blobs.glob("*") if p.is_file()) if blobs.is_dir() else 0


def _fetch(model):
    """download one model, measuring progress against the size hugging face gives for it."""
    from huggingface_hub import HfApi, snapshot_download

    use_token = token() if model["gated"] else None
    info = HfApi().model_info(model["repo"], files_metadata=True, token=use_token)
    total = sum(f.size or 0 for f in info.siblings)
    start = _blob_bytes(model["repo"])
    _check_space(model, max(0, total - start))
    _download.update(repo=model["repo"], done=0, total=total)
    finished = threading.Event()

    def measure():
        while not finished.wait(POLL_S):
            _download["done"] = min(total, max(0, _blob_bytes(model["repo"]) - start))

    threading.Thread(target=measure, daemon=True).start()
    try:
        snapshot_download(model["repo"], token=use_token)
    finally:
        finished.set()
    _download["done"] = total


def _download_missing():
    from huggingface_hub.errors import GatedRepoError, HfHubHTTPError

    try:
        for model in _models():
            # the models that need no token download without one
            if not _cached(model) and (token() or not model["gated"]):
                _fetch(model)
    except GatedRepoError:
        _download["error"] = "The speaker detection model needs a token whose account has accepted its terms"
    except HfHubHTTPError as err:
        _download["error"] = f"Hugging Face answered: {err}"
    except OSError as err:
        if err.errno == errno.ENOSPC:
            _download["error"] = "Not enough disk space to finish downloading the models. Free some space and try again"
        elif os.environ.get("HF_HUB_OFFLINE") == "1":
            _download["error"] = "HF_HUB_OFFLINE in .env stops downloads. Take it out to download the models"
        else:
            _download["error"] = f"Couldn't download the models: {err}"
    except Exception as err:
        _download["error"] = str(err) if isinstance(err, RuntimeError) else f"Couldn't download the models: {err}"
    finally:
        _download.update(running=False, repo=None)


# main
def token():
    """the token in use, from the keychain, else .env, or None."""
    return _stored() or os.environ.get(ACCOUNT, "").strip() or None


def token_source():
    if _stored():
        return "keychain"
    return "env" if os.environ.get(ACCOUNT, "").strip() else None


def masked_token():
    key = token()
    return "*" * 24 + key[-3:] if key and len(key) > 3 else None


def save_token(value):
    value = value.strip()
    if not value.startswith("hf_") or " " in value:
        raise ValueError("That doesn't look like a Hugging Face token, which starts with hf_")
    keychain.put(ACCOUNT, value)


def remove_token():
    keychain.forget(ACCOUNT)


def model_ready():
    """whether the speaker detection model is downloaded, so no token is needed."""
    return _cached(MODELS[1])


def models_state():
    """each model and whether it's downloaded, and how a download in progress is going.
    token says whether there's a hugging face token: without one, only the models that
    aren't gated download."""
    return {"models": [{**{k: m[k] for k in ("repo", "label", "detail", "size", "gated")}, "ready": _cached(m)}
                       for m in _models()],
            "token": token() is not None,
            "download": {k: _download[k] for k in ("running", "repo", "done", "total", "error")}}


def download():
    """start downloading whichever models aren't in the cache yet, in the background."""
    if _download["running"]:
        return
    _download.update(running=True, repo=None, done=0, total=0, error=None)
    threading.Thread(target=_download_missing, daemon=True).start()


def check():
    """raises RuntimeError saying what's wrong when the token can't download the model."""
    from huggingface_hub import auth_check, whoami
    from huggingface_hub.errors import GatedRepoError, HfHubHTTPError, RepositoryNotFoundError

    if not token():
        raise RuntimeError("Add a Hugging Face token first")
    if os.environ.get("HF_HUB_OFFLINE") == "1":
        raise RuntimeError("HF_HUB_OFFLINE in .env keeps the app offline, so the token can't be checked")
    try:
        # a bad token reads as no token, which the gated model turns away like unaccepted terms
        whoami(token=token())
    except HfHubHTTPError:
        raise RuntimeError("Hugging Face didn't accept the token") from None
    except OSError as err:
        raise RuntimeError(f"Couldn't reach Hugging Face: {err}") from None
    try:
        auth_check(DIARIZATION_REPO, token=token())
    except GatedRepoError:
        raise RuntimeError("The token works, but its account hasn't accepted the model's terms yet") from None
    except RepositoryNotFoundError:
        raise RuntimeError("Hugging Face didn't accept the token") from None
    except HfHubHTTPError as err:
        raise RuntimeError(f"Hugging Face answered: {err}") from None
    except OSError as err:
        raise RuntimeError(f"Couldn't reach Hugging Face: {err}") from None
