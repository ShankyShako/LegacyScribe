"""Word helpers shared by synth_filter.py and score.py: content words (no stopwords or fillers) and a
crude stem (number words as digits, common suffixes off) so "meetings" matches "meeting"."""
import re

STOP = set("""a an the and or but so if then than that this these those there here it its it's i i'm i've i'd i'll
me my mine we we're we've us our you you're you've your he she him her his they them their is are was were be been
being am do does did done have has had having to of in on at by for with from up down out over into onto about as
not no yes just like um uh oh okay ok well also too very really what which who whom whose when where why how all any
some each every can could would should will shall may might must let let's get got go going gonna wanna kind sort
one thing things something anything maybe yeah right actually basically""".split())
NUMBERS = {w: str(i) for i, w in enumerate("zero one two three four five six seven eight nine ten eleven twelve".split())}


def words(text):
    """Lowercase words; "p.m."/"U.S." lose their dots and "3pm" splits, so "3pm" matches "3 p.m."."""
    text = re.sub(r"\b(\w)\.(?=\w\.)|(?<=\b\w)\.", r"\1", text.lower().replace("’", "'"))
    text = re.sub(r"(?<=\d)(?=[a-z])|(?<=[a-z])(?=\d)", " ", text)
    return re.findall(r"[\w']+", text)


def stem(w):
    w = NUMBERS.get(w, w)
    for suffix in ("'s", "'d", "ing", "ed", "es", "s", "ly"):
        if len(w) > len(suffix) + 2 and w.endswith(suffix):
            return w[: -len(suffix)]
    return w


def content(text):
    return [w for w in words(text) if w not in STOP]


def new_content(answer, heard):
    """Content words of the answer whose stem appears nowhere in the heard text."""
    seen = {stem(w) for w in words(heard)}
    return [w for w in content(answer) if stem(w) not in seen]


def dropped_content(answer, heard):
    """Distinct content-word stems of the heard text that the answer lost."""
    kept = {stem(w) for w in words(answer)}
    return {stem(w) for w in content(heard)} - kept, {stem(w) for w in content(heard)}
