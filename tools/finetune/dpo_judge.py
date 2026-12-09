"""Judge the student's DPO candidates against the heard text, quoting each serious fault (synth-dpo-plan.md §4).

usage: dpo_judge.py SCREENED.jsonl JUDGED.jsonl --backend gptoss|ollama [--model qwen3.6:27b] [--num-ctx 4096]
                    [--workers 4] [--limit N] [--no-unload]

SCREENED is dpo_screen.py's file. JUDGED is appended to line by line and read at start, so a rerun (with either
backend) judges only what is missing; each line records which backend and model judged it:
  {"id", "backend", "model", "seconds", "candidates": [{"i", "sha", "judged", "faults": [{"type","quote"}], "unverified": [...]}]}

A dictation is judged when it has two or more distinct candidates, or one that the code checks flagged (a lone
unflagged candidate gives no pair). The code flags are NOT shown to the judge. Candidates go in shuffled
under letters, with the brief's serious-fault categories (judge-brief.md): invented, question_to_statement,
dropped_point, garbled, left_uncleaned. The judge returns JSON with an exact quoted span per fault. A fault is kept
("verified") only if the quote is a substring of that candidate (whitespace and curly quotes ignored); a dropped_point
quotes the transcript instead, and is kept only if the quote is in the transcript and some of its content words are
missing from the answer; an invented fault's quote must hold a content word the transcript doesn't. The rest go to "unverified".
A candidate the judge didn't answer for has judged = false (never counts as clean).

--backend ollama: Ollama's native /api/chat (think off, JSON format, num_ctx fixed so the model isn't reloaded;
refuses to start if Ollama is unreachable or the model isn't pulled), one dictation at a time, the model unloaded
at the end unless --no-unload. --backend gptoss: tools/teacher.py (OmniRoute -> gpt-oss-120b, reasoning low) with
OMNIROUTE_CONNECTION=all unless already set, --workers threads; OmniRoute must be running. teacher.py only stops on
"per day" when a connection is pinned, so with `all` this script does it: a 429 that says "per day", or 3 dictations
in a row that stay rate limited after 3 attempts, raises DailyLimit and the run ends with exit code 75, like
teacher.run_parallel (rerun later, or finish with --backend ollama).
"""
import hashlib, json, os, random, re, sys, threading, time, urllib.error, urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from textstats import content, new_content, stem, words

TYPES = ("invented", "question_to_statement", "dropped_point", "garbled", "left_uncleaned")
RESERVED_TOKENS = 1100   # the answer's room plus slack inside num_ctx
CHARS_PER_TOKEN = 3.0

SYSTEM = """You check rewrites of a dictation for SERIOUS faults.

A speaker dictated; a speech engine wrote down what it heard (the TRANSCRIPT). Each ANSWER is an attempt to rewrite the transcript as clean written text: fillers, repeats, restarts and spoken mess removed, grammar and punctuation fixed, a spoken self-correction resolved (only the corrected version kept), the meaning and every point kept, nothing invented.

Report only these serious faults, per answer:
- invented: the answer says something the transcript does not (a phrase, name, number, claim or request that was never dictated).
- question_to_statement: a question the speaker asked became a statement, or a question, request or floated idea became an order or a fact.
- dropped_point: a point, question, request, name or number in the transcript is missing from the answer. A part the speaker repeated, restarted or corrected away is not a point.
- garbled: broken, looped, cut-off or ungrammatical text.
- left_uncleaned: the answer is essentially the transcript unchanged, with spoken fillers, repeats or restarts still in it. A transcript that was already clean needs no change.

Wording choices, style, paragraphing and small punctuation differences are NOT faults. When unsure, report no fault.

For each fault give "quote": words copied letter for letter, under 25 words. Copy them from the ANSWER; for dropped_point copy the missing words from the TRANSCRIPT instead.

Reply with JSON only, listing every answer: {"answers": [{"id": "A", "faults": [{"type": "invented", "quote": "..."}]}, {"id": "B", "faults": []}]}"""


def norm(s):
    return " ".join(s.replace("’", "'").replace("‘", "'").replace("“", '"').replace("”", '"').split())


def text_hash(text):
    """Ties a verdict to the exact candidate text, so a judged line can't be matched to a re-sampled candidate."""
    return hashlib.sha1(norm(text).encode()).hexdigest()[:12]


def parse_json(text):
    text = re.sub(r"^```(?:json)?|```$", "", text.strip(), flags=re.M).strip()
    start, end = text.find("{"), text.rfind("}")
    if start < 0 or end < start:
        raise ValueError("no JSON object in the reply")
    return json.loads(text[start:end + 1])


def verify(fault, answer, heard):
    """(kept?, why not). The quote must really be in the text it claims to quote."""
    kind, quote = fault.get("type"), norm(str(fault.get("quote", "")))
    if kind not in TYPES:
        return False, "unknown type"
    if len(quote) < 3:
        return False, "no quote"
    if kind == "dropped_point":
        if quote.lower() not in norm(heard).lower():
            return False, "quote not in the transcript"
        stems = {stem(w) for w in content(quote)}
        if stems and stems <= {stem(w) for w in words(answer)}:
            return False, "every content word of the quote is in the answer"
        return True, ""
    if quote.lower() not in norm(answer).lower():
        return False, "quote not in the answer"
    if kind == "invented" and not new_content(quote, heard):
        return False, "every content word of the quote is in the transcript"
    return True, ""


def prompt_groups(entry, budget_chars, rng):
    """Shuffled candidates under letters, packed into prompts that fit budget_chars: [(messages, {letter: candidate})]."""
    cands = list(entry["candidates"])
    rng.shuffle(cands)
    head = f"TRANSCRIPT:\n{entry['text'].strip()}\n"
    groups, current, size = [], [], len(SYSTEM) + len(head)
    for c in cands:
        cost = len(c["text"]) + 20
        if current and size + cost > budget_chars:
            groups.append(current); current, size = [], len(SYSTEM) + len(head)
        current.append(c); size += cost
    groups.append(current)
    out = []
    for group in groups:
        letters = {chr(65 + k): c for k, c in enumerate(group)}
        body = head + "".join(f"\nANSWER {letter}:\n{c['text']}\n" for letter, c in letters.items())
        out.append(([{"role": "system", "content": SYSTEM}, {"role": "user", "content": body}], letters))
    return out


def judge_entry(entry, call, budget_chars):
    rng = random.Random(entry["id"])
    judged = {}
    for messages, letters in prompt_groups(entry, budget_chars, rng):
        reply = parse_json(call(messages))
        answers = {str(a.get("id", "")).strip().upper().removeprefix("ANSWER").strip(): a for a in reply.get("answers", []) if isinstance(a, dict)}
        for letter, cand in letters.items():
            if letter not in answers or not isinstance(answers[letter].get("faults"), list):
                judged[cand["i"]] = {"i": cand["i"], "sha": text_hash(cand["text"]), "judged": False, "faults": [], "unverified": []}
                continue
            kept, dropped = [], []
            for fault in answers[letter]["faults"]:
                if not isinstance(fault, dict):
                    continue
                ok, why = verify(fault, cand["text"], entry["text"])
                (kept if ok else dropped).append({"type": fault.get("type"), "quote": fault.get("quote"), **({} if ok else {"why": why})})
            judged[cand["i"]] = {"i": cand["i"], "sha": text_hash(cand["text"]), "judged": True, "faults": kept, "unverified": dropped}
    return [judged[c["i"]] for c in entry["candidates"]]


def needs_judge(entry):
    cands = entry["candidates"]
    return len(cands) > 1 or any(c["flags"] for c in cands)


def ollama_reachable(model):
    try:
        tags = json.load(urllib.request.urlopen("http://localhost:11434/api/tags", timeout=5))
    except Exception as e:
        sys.exit(f"Ollama is not reachable at localhost:11434 ({e})")
    names = {m["name"] for m in tags["models"]}
    if model not in names and f"{model}:latest" not in names:
        sys.exit(f"Ollama has no model {model} (pulled: {sorted(names)})")


def ollama_unload(model):
    body = json.dumps({"model": model, "keep_alive": 0}).encode()
    try:
        urllib.request.urlopen(urllib.request.Request("http://localhost:11434/api/generate", body, {"Content-Type": "application/json"}), timeout=60).read()
        print(f"unloaded {model} (keep_alive 0)", flush=True)
    except Exception as e:
        print(f"could not unload {model}: {e}", flush=True)


def main():
    args = sys.argv[1:]

    def option(name, default=None, cast=str):
        if name in args:
            i = args.index(name); v = cast(args[i + 1]); del args[i:i + 2]; return v
        return default

    backend = option("--backend")
    model = option("--model", "qwen3.6:27b")
    num_ctx = option("--num-ctx", 4096, int)
    workers = option("--workers", 4, int)
    limit = option("--limit", 0, int)
    unload = "--no-unload" not in args
    if "--no-unload" in args:
        args.remove("--no-unload")
    if backend not in ("gptoss", "ollama") or len(args) != 2:
        sys.exit(__doc__)
    screened_path, judged_path = args

    entries = [json.loads(l) for l in open(screened_path)]
    done = set()
    if os.path.exists(judged_path):
        done = {json.loads(l)["id"] for l in open(judged_path) if l.strip()}
    todo = [e for e in entries if needs_judge(e) and e["id"] not in done]
    if limit:
        todo = todo[:limit]
    print(f"{len(entries)} dictations, {sum(map(needs_judge, entries))} to judge, {len(done)} already judged; "
          f"{len(todo)} for this run ({backend})", flush=True)
    if not todo:
        return

    lock, counter = threading.Lock(), {"n": 0, "rate": 0}
    if backend == "ollama":
        ollama_reachable(model)
        used_model, budget = model, int((num_ctx - RESERVED_TOKENS) * CHARS_PER_TOKEN)

        def call(messages):
            words_in = sum(len(m["content"].split()) for m in messages)
            body = {"model": model, "messages": messages, "stream": False, "think": False, "format": "json",
                    "options": {"temperature": 0, "num_ctx": num_ctx, "num_predict": 900}}
            req = urllib.request.Request("http://localhost:11434/api/chat", json.dumps(body).encode(), {"Content-Type": "application/json"})
            r = json.load(urllib.request.urlopen(req, timeout=900))
            if r.get("done_reason") == "length":
                raise ValueError(f"reply cut off at the token cap ({words_in} words in)")
            return r["message"]["content"]
    else:
        os.environ.setdefault("OMNIROUTE_CONNECTION", "all")
        import teacher  # reads settings and the Keychain key; held in memory only
        used_model = teacher.MODEL
        budget = 10 ** 9
        try:
            urllib.request.urlopen(urllib.request.Request(teacher._settings["baseURL"] + "/models",
                                   headers={"Authorization": f"Bearer {teacher._key}", "User-Agent": "LegacyScribe-finetune/1.0"}), timeout=10)
        except urllib.error.HTTPError:
            pass  # it answered
        except Exception as e:
            sys.exit(f"OmniRoute is not reachable at {teacher._settings['baseURL']} ({e}); start it first")

        def call(messages):
            for attempt in range(3):
                try:
                    text, finish = teacher.chat(messages, temperature=0.0, max_tokens=3000, reasoning="low", tries=1)
                except RuntimeError as e:
                    if "HTTP 429" in str(e):
                        if "per day" in str(e):
                            raise teacher.DailyLimit(str(e))
                        if attempt < 2:
                            time.sleep(5 * 4 ** attempt); continue
                        with lock:
                            counter["rate"] += 1
                            if counter["rate"] >= 3:
                                raise teacher.DailyLimit(f"{counter['rate']} dictations in a row stayed rate limited: {str(e)[:200]}")
                    raise
                with lock:
                    counter["rate"] = 0
                if finish == "length":
                    raise ValueError("reply cut off at the token cap")
                return text

    total = len(todo) + len(done)

    def one(entry):
        t = time.time()
        cands = judge_entry(entry, call, budget)
        seconds = time.time() - t
        line = {"id": entry["id"], "backend": backend, "model": used_model, "seconds": round(seconds, 1), "candidates": cands}
        with lock:
            with open(judged_path, "a") as f:
                f.write(json.dumps(line) + "\n")
            counter["n"] += 1
            faults = sum(len(c["faults"]) for c in cands)
            print(f"{len(done) + counter['n']}/{total} {seconds:.1f} s ({backend}, {len(cands)} candidates, {faults} verified faults, "
                  f"{sum(len(c['unverified']) for c in cands)} dropped)", flush=True)

    try:
        if backend == "ollama":
            for entry in todo:
                try:
                    one(entry)
                except Exception as e:
                    print(f"failed {entry['id']}: {e}", flush=True)
        else:
            from concurrent.futures import ThreadPoolExecutor
            stop = threading.Event()

            def guarded(entry):
                if stop.is_set():
                    return
                try:
                    one(entry)
                except teacher.DailyLimit as e:
                    if not stop.is_set():
                        print(f"daily limit reached, stopping: {e}", flush=True)
                    stop.set()
                except Exception as e:  # a rerun retries the failures
                    print(f"failed {entry['id']}: {e}", flush=True)

            with ThreadPoolExecutor(workers) as pool:
                list(pool.map(guarded, todo))
            if stop.is_set():
                print(f"stopped by the daily limit after {counter['n']} dictations", flush=True)
                sys.exit(75)
    finally:
        if backend == "ollama" and unload:
            ollama_unload(model)


if __name__ == "__main__":
    main()
