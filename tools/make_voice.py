#!/usr/bin/env python3
"""Build a Polish voice profile from messages you have written.

Put your messages in a plain text file, separated by a line containing only "---".
Longer messages (a few sentences or more) teach the model the most.

    python3 tools/make_voice.py my_messages.txt

This writes ~/Library/Application Support/Polish/voice.json. Open it afterwards and
describe how you write in "styleNotes"; the notes matter as much as the examples.
Names written as @First Last are replaced with @teammate, because real names in the
examples make the model invent @mentions.
"""
import json
import re
import sys
from pathlib import Path

NAME = re.compile(r"@[A-Z][\w\-'’]*(?: [A-Z][\w\-'’]*){0,2}")
OUT = Path.home() / "Library/Application Support/Polish/voice.json"

NOTES_TEMPLATE = """- Describe how you write, one habit per line. For example:
- Leads with the answer, no greeting.
- Short paragraphs, bullet lists for numbers.
- Ends with a clear next step."""


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    raw = Path(sys.argv[1]).read_text()
    messages = [m.strip() for m in re.split(r"^\s*---\s*$", raw, flags=re.M)]
    examples = [{"text": NAME.sub("@teammate", m)} for m in messages if len(m) >= 120]
    if not examples:
        sys.exit("No messages of 120+ characters found. Separate messages with a line containing ---")

    notes = NOTES_TEMPLATE
    if OUT.exists():
        notes = json.loads(OUT.read_text()).get("styleNotes", notes)   # keep notes you already wrote

    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps({
        "styleNotes": notes,
        "applyTo": ["Professional", "Expand"],
        "examplesPerPrompt": 4,
        "examples": examples,
    }, indent=1, ensure_ascii=False))
    print(f"Wrote {len(examples)} examples to {OUT}")
    if notes == NOTES_TEMPLATE:
        print("Next: edit styleNotes in that file to describe how you write.")


if __name__ == "__main__":
    main()
