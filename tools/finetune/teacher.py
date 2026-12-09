"""The user's primary rewrite endpoint (OmniRoute → gpt-oss-120b) as a small client for offline jobs.

Settings come from hex_settings.json's rewritePrimary; the key is read from the Keychain and held in
memory only. Every request is pinned to one Groq key in OmniRoute (`x-omniroute-connection`, the
connection named "main" unless OMNIROUTE_CONNECTION names another id; OMNIROUTE_CONNECTION=all lets
OmniRoute spread calls over every key as usual), so a long job can't fan out over
all of OmniRoute's keys; OmniRoute doesn't fall back to another key for a pinned request. When that key's
free daily allowance runs out, the job stops (DailyLimit) instead of retrying. `run_parallel` maps a function over items with a few threads and appends each result to
a JSONL file as it lands, so a rerun skips what is already done.
"""
import json, os, sqlite3, subprocess, sys, threading, time, urllib.error, urllib.request
from concurrent.futures import ThreadPoolExecutor

DATA = os.path.expanduser("~/Library/Application Support/LegacyScribe")
_settings = json.load(open(os.path.join(DATA, "hex_settings.json")))["rewritePrimary"]
_key = subprocess.run(["security", "find-generic-password", "-s", "com.genovamongalo.LegacyScribe.rewrite",
                       "-a", "apiKey.primary", "-w"], capture_output=True, text=True).stdout.strip()
MODEL = _settings["model"]


def _pinned_connection():
    if os.environ.get("OMNIROUTE_CONNECTION"):
        return None if os.environ["OMNIROUTE_CONNECTION"] == "all" else os.environ["OMNIROUTE_CONNECTION"]
    provider = MODEL.split("/")[0]
    db = os.path.expanduser("~/.omniroute/storage.sqlite")
    rows = sqlite3.connect(f"file:{db}?mode=ro", uri=True).execute(
        "SELECT id FROM provider_connections WHERE provider = ? AND name = 'main' AND is_active = 1", (provider,)).fetchall()
    if len(rows) != 1:
        sys.exit(f"teacher: no single active '{provider}' connection named main in OmniRoute; set OMNIROUTE_CONNECTION")
    return rows[0][0]


CONNECTION = _pinned_connection()


class DailyLimit(Exception):
    """The pinned key has used its daily allowance (Groq free tier: 200K tokens / 1K requests a day)."""


def chat(messages, temperature=0.2, max_tokens=4096, reasoning=None, tries=5):
    """One chat completion. Returns (content, finish_reason). Retries rate limits and 5xx with backoff."""
    body = {"model": MODEL, "messages": messages, "temperature": temperature, "max_tokens": max_tokens,
            "reasoning_effort": reasoning or _settings.get("reasoningEffort", "low")}
    req = urllib.request.Request(_settings["baseURL"] + "/chat/completions", json.dumps(body).encode(),
                                 {"Content-Type": "application/json", "Authorization": f"Bearer {_key}",
                                  "User-Agent": "LegacyScribe-finetune/1.0",
                                  **({"x-omniroute-connection": CONNECTION} if CONNECTION else {})})
    for attempt in range(tries):
        try:
            r = json.load(urllib.request.urlopen(req, timeout=300))
            choice = r["choices"][0]
            return (choice["message"].get("content") or "").strip(), choice.get("finish_reason")
        except urllib.error.HTTPError as e:
            detail = e.read()[:600]
            if e.code == 429 and b"per day" in detail and CONNECTION:  # unpinned, OmniRoute tries another key
                raise DailyLimit(detail.decode(errors="replace"))
            if e.code in (429, 500, 502, 503, 504) and attempt < tries - 1:
                print(f"HTTP {e.code}, retry {attempt + 1}", file=sys.stderr, flush=True)
                time.sleep(min(60, 4 * 2 ** attempt)); continue
            raise RuntimeError(f"HTTP {e.code}: {detail[:300]!r}")
        except (urllib.error.URLError, TimeoutError) as e:
            if attempt < tries - 1:
                time.sleep(4 * 2 ** attempt); continue
            raise RuntimeError(str(e))


def run_parallel(items, fn, out_path, key="id", workers=8):
    """fn(item) -> dict (gets item[key] added). Appends to out_path; skips keys already there."""
    done = set()
    if os.path.exists(out_path):
        done = {json.loads(l)[key] for l in open(out_path) if l.strip()}
    todo = [it for it in items if it[key] not in done]
    lock, counts, stop = threading.Lock(), {"ok": 0, "failed": 0}, threading.Event()
    print(f"{len(done)} done, {len(todo)} to go", flush=True)

    def one(it):
        if stop.is_set():
            return
        try:
            res = fn(it)
        except DailyLimit as e:
            if not stop.is_set():
                print(f"daily limit reached, stopping: {e}", flush=True)
            stop.set()
            return
        except Exception as e:  # keep going; a rerun retries the failures
            with lock:
                counts["failed"] += 1
                print(f"failed {it[key]}: {e}", flush=True)
            return
        res[key] = it[key]
        with lock:
            with open(out_path, "a") as f:
                f.write(json.dumps(res) + "\n")
            counts["ok"] += 1
            if counts["ok"] % 25 == 0:
                print(f"{counts['ok']}/{len(todo)}", flush=True)

    with ThreadPoolExecutor(workers) as pool:
        list(pool.map(one, todo))
    print(counts, flush=True)
    if stop.is_set():
        sys.exit(75)  # EX_TEMPFAIL: rerun after the key's daily window resets
    return counts
