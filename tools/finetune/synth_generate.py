"""Generate synthetic dictations (speech-engine output, before any cleanup) with the teacher endpoint.

usage: synth_generate.py pool.jsonl OUT.jsonl --requests N [--seed 21] [--workers 8]

Each request asks for a handful of dictations, each with its own sampled topic, destination, length
and messiness, plus 3 transcripts from the pool's train split as a style anchor (never the 30 valid
dictations; the 40 eval dictations are a separate file and never read here). Fluency per length
bucket follows the real pool (short dictations are mostly fluent, long ones almost never), and long
buckets are oversampled because that is where the student's faults are. OUT.jsonl gets one line per
request: {"id", "specs", "dictations": [{"text", "questions", "points"}], "finish"}. Resumable.
"""
import json, os, random, re, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from teacher import chat, run_parallel

TOPICS = [
    "a prompt to an AI coding assistant about a bug in a macOS Swift app",
    "a prompt to an AI coding assistant asking for a new feature in a menu-bar app",
    "a prompt to an AI coding assistant about refactoring or tests",
    "a prompt to an AI assistant asking it to research tools or compare options",
    "design feedback on an app's settings screen or onboarding",
    "a note to self about what to do next on a side project",
    "an email to a professor about an assignment, deadline or grade",
    "a message to a classmate about a group project",
    "a Slack message to a teammate about a pull request or release",
    "a follow-up after a meeting with action items",
    "planning a hackathon poster and demo",
    "machine-learning experiment notes: training runs, results, next steps",
    "speech recognition or dictation quality, misheard words, accuracy",
    "scheduling: moving a meeting, availability, time zones",
    "errands and a shopping list",
    "a message to a friend or family member about weekend plans",
    "cooking or a recipe change",
    "travel plans and bookings",
    "a bug report for an open-source project",
    "a reply to a customer or user who reported a problem",
    "money, a subscription or a bill",
    "health, an appointment or exercise routine",
    "a reflection on a book, video or podcast",
    "a request to a landlord, office or support desk",
    "brainstorming product names or marketing copy",
    "a status update to a manager or mentor",
    "home network, computer setup or a broken gadget",
    "writing an essay or report outline",
    "a question to an AI assistant about how something works",
    "a thank-you or apology note",
]
DESTINATIONS = ["a chat message", "an email", "a prompt to an AI assistant", "a note or document"]
# (label, min words, max words, weight, chance it's fluent): weights = the pool's share, the two long
# buckets ×3; fluent chances measured on the 262 train dictations (within 15% WER of the pasted text).
BUCKETS = [("1-10", 3, 10, 14, 0.9), ("11-40", 11, 40, 37, 0.6), ("41-80", 41, 80, 26, 0.2),
           ("81-200", 81, 200, 60, 0.05), ("200-400", 201, 400, 9, 0.0)]
MESSY = {
    "fluent": "careful speech the engine got right: little to fix, at most one tiny slip.",
    "light": "everyday speech with a little mess:",
    "heavy": "rambling, thinking-aloud speech with plenty of mess:",
}
# Traits are described, not quoted: quoted examples were copied into nearly every dictation.
LIGHT_TRAITS = [
    "a couple of fillers", "one word said twice where the speaker stumbled",
    "one phrase abandoned and restarted", "a long sentence that runs on with 'and'",
    "a question asked without a question mark", "a casual contraction or slang form",
]
HEAVY_TRAITS = LIGHT_TRAITS + [
    "fillers throughout (pick ones that fit: um, uh, like, you know, I mean, kind of, basically)",
    "a self-correction: the speaker replaces something they just said (a day, number, name or word) "
    "with their own correction word ('no', 'sorry', 'I mean', 'actually', 'wait', 'or rather')",
    "a technical term or name written as a similar-sounding common word (write only the wrong word, "
    "as the engine would; the speaker doesn't notice it)",
    "a sentence break in an odd place, splitting one thought in two",
    "a point repeated a second time in different words",
    "a trailing hedge ('or something', 'and stuff', 'I guess')",
    "the speaker cancelling what they just said ('scratch that', 'never mind', 'forget that')",
    "a missing period or a lowercase start",
]
EXTRAS = [
    "Include a direct question the speaker asks.",
    "Float an idea as a question ('maybe we could...?', 'what if...').",
    "Make a request of the listener.",
    "Cover several separate points or topics.",
    "Include a number, date or time.",
    "Mention a product, library or person's name.",
    "Leave one thought slightly unfinished.",
]

PROMPT = """You write realistic DICTATION TRANSCRIPTS: what a speech-to-text engine (it adds punctuation and \
capitals) outputs when someone talks into a dictation app instead of typing. They are raw speech, \
not written text: people think aloud, circle back and speak in fragments. Never clean them up.

Here are real transcripts from this user, for voice and topics (do not copy them):
{anchors}

Write {n} new dictations, one per spec:
{specs}

Rules: first person, as said aloud by the user; word counts must fall in each spec's range; no \
stage directions, quotes around the whole text, or labels. The speaker can't see the transcript: \
never mention the engine, a mishearing or a trait unless the spec's topic is about speech recognition. Every dictation must sound different: \
its own wording for each trait, its own openings, people's names and details. Never reuse a \
phrase, correction or name across dictations; only some address the listener by name. For each, count "questions" (questions the speaker actually asks, \
with or without "?") and "points" (separate things said or asked).

Answer with JSON only: {{"dictations": [{{"text": "...", "questions": 0, "points": 1}}, ...]}}"""


def sample_spec(rng):
    label, lo, hi, _, fluent = rng.choices(BUCKETS, weights=[b[3] for b in BUCKETS])[0]
    messy = "fluent" if rng.random() < fluent else rng.choice(["light", "heavy", "heavy"])
    extras = rng.sample(EXTRAS, rng.choice([0, 1, 1, 2]) if hi > 10 else 0)
    if hi > 80 and "Cover several separate points or topics." not in extras:
        extras.append("Cover several separate points or topics.")
    traits = [] if messy == "fluent" else rng.sample(LIGHT_TRAITS, 2) if messy == "light" else rng.sample(HEAVY_TRAITS, rng.choice([4, 5]))
    return {"bucket": label, "min": lo, "max": hi, "messiness": messy, "traits": traits,
            "topic": rng.choice(TOPICS), "destination": rng.choice(DESTINATIONS), "extras": extras}


def build_requests(pool, n, seed, excluded=frozenset()):
    rng = random.Random(seed)
    valid = set(p["id"] for p in random.Random(16).sample(pool, 30))  # build_dataset.py's split
    anchors = [p["transcript"] for p in pool if p["id"] not in valid and p["id"] not in excluded
               and len(p["transcript"].split()) >= 12]
    reqs = []
    for i in range(n):
        specs, words = [], 0
        while len(specs) < 8 and words < 1200:
            s = sample_spec(rng); specs.append(s); words += s["max"]
        reqs.append({"id": f"r{seed}-{i:05d}", "specs": specs, "anchors": rng.sample(anchors, 3)})
    return reqs


def generate(req):
    anchors = "\n".join(f"- {a}" for a in req["anchors"])
    specs = "\n".join(
        f"{k + 1}. {s['min']}–{s['max']} words; {s['destination']} about {s['topic']}; {MESSY[s['messiness']]}"
        + (" " + "; ".join(s["traits"]) + "." if s["traits"] else "")
        + (" " + " ".join(s["extras"]) if s["extras"] else "")
        for k, s in enumerate(req["specs"]))
    text, finish = chat([{"role": "user", "content": PROMPT.format(anchors=anchors, n=len(req["specs"]), specs=specs)}],
                        temperature=1.0, max_tokens=12000)
    m = re.search(r"\{.*\}", text, re.S)
    items = json.loads(m.group(0))["dictations"] if m else []
    return {"specs": req["specs"], "dictations": items, "finish": finish}


if __name__ == "__main__":
    args = sys.argv[1:]
    opt = lambda name, default: (args.pop(args.index(name) + 1), args.remove(name))[0] if name in args else default
    n, seed, workers = int(opt("--requests", 10)), int(opt("--seed", 21)), int(opt("--workers", 8))
    pool = [json.loads(l) for l in open(args[0])]
    # Dictations that aren't the user's speech never serve as style anchors (excluded.json beside the pool).
    excl_path = os.path.join(os.path.dirname(os.path.abspath(args[0])), "excluded.json")
    excluded = set(json.load(open(excl_path))["dictations"]) if os.path.exists(excl_path) else set()
    run_parallel(build_requests(pool, n, seed, excluded), generate, args[1], workers=workers)
