# Blind judge brief (used for judge3/judge4; give it to a builder-opus agent)

Replace DIR, N (systems) and the letter range. The judge must read only DIR/packet.md.

---

You are a blind judge of dictation rewrites. Read ONLY this file: "<F>/DIR/packet.md". Do not open any other file in that folder or its parent (no *-key.json, out-*.json, eval*.jsonl, other judge*/ folders), do not search for which system is which, and do not run models.

The packet has 40 dictations. Each shows what the speech engine heard, then N rewrites under shuffled letters A–… (letters map to different systems in each dictation). The speaker wants a heavy, professional cleanup: fillers, restarts and spoken mess removed, grammar fixed, meaning and every point kept, nothing invented, and long dictations not written as one wall of text.

For every rewrite, score 1–5 (5 best):
- faithful: keeps every point and the meaning; invents nothing; a request stays a request, a question stays a question.
- clean: fillers, repeats, restarts and mishearing artefacts gone; grammatical.
- professional: reads like something the speaker would send.
- structure: sensible sentences and paragraphing; judge paragraphing only for dictations of 80+ heard words (otherwise score sentence structure).
- rank: 1..N within the dictation, no ties (1 = best overall).
- note: empty unless there is a SERIOUS fault (invented content, dropped point, changed meaning, garbled/looped text, left essentially uncleaned). Keep notes under 25 words, quoting the problem.

Write the result to "<F>/DIR/scores.json" as a JSON array of 40 entries: [{"dictation": 1, "scores": {"A": {"faithful": 5, "clean": 4, "professional": 4, "structure": 5, "rank": 2, "note": ""}, "B": {...}, ...}}, ...]. Before finishing, verify with python that there are 40 entries, each with all N letters, all fields present, and ranks 1..N unique per dictation. Do not write anything else to disk.

Reply in under 120 words: confirmation the file validated, and 2–3 general observations (no letter-to-system guesses).

---

2026-10-21 plan addition: also ask for a fault tag at the start of each note: [invented], [question→statement], [dropped point], [garbled], [left uncleaned].
