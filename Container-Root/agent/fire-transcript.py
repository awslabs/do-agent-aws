#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
"""fire-transcript.py <fire-N.jsonl> - the plain transcript of one autonomy-loop fire from its stream-json record.

loop.sh runs every fire with `claude -p ... --output-format stream-json --verbose > fire-N.jsonl 2>&1` and then this reducer
into fire-N.out, the plain transcript the loop has always kept (fire-outcome.sh, the END line, the carry logic and loop-view
read it). Printed, in order:
  - every line of the record that is not a JSON event, verbatim: claude's own plain lines - `Ignoring --allowedTools rule
    "<rule>": ...`, an `API Error: ...` line an older CLI prints bare, stderr noise - so fire-outcome.sh classifies them as
    before (the first line beginning API Error, the Ignoring line);
  - the `result` event's text when the stream has one (what `claude -p` printed alone before: the fire's answer, or the
    `API Error: ...` text a fire that could not use its credentials ends with);
  - otherwise - the fire was killed at its timeout before the result (exit status 124/137), or the record ends mid-event -
    a marker line `TRANSCRIPT CUT before the result event: <n> events read` and the fire's last steps (the last TAIL_STEPS
    assistant text blocks and tool calls, each clipped), so a killed fire leaves what it was doing instead of a 0-byte .out.
A malformed last line (the kill came mid-write) is skipped, never a crash. Exit status 0; 2 when the record cannot be read
(loop.sh then copies the record itself into the .out).
"""
import json
import sys

TAIL_STEPS = 8
CLIP = 400


def clip(text):
    text = " ".join(str(text).split())
    return text if len(text) <= CLIP else text[: CLIP - 3] + "..."


def text_blocks(message):
    """the text blocks and the tool calls of an assistant message, as plain lines"""
    out = []
    content = (message or {}).get("content")
    if isinstance(content, str):
        if content.strip():
            out.append(clip(content))
        return out
    for block in content or []:
        if not isinstance(block, dict):
            continue
        if block.get("type") == "text" and str(block.get("text", "")).strip():
            out.append(clip(block["text"]))
        elif block.get("type") == "tool_use":
            inp = block.get("input") or {}
            hint = inp.get("command") or inp.get("file_path") or inp.get("pattern") or inp.get("description") or ""
            out.append("[tool %s] %s" % (block.get("name", "?"), clip(hint)) if hint else "[tool %s]" % block.get("name", "?"))
    return out


def main(argv):
    if len(argv) != 2:
        sys.stderr.write("usage: fire-transcript.py <fire-N.jsonl>\n")
        return 2
    try:
        with open(argv[1], "r", encoding="utf-8", errors="replace") as fh:
            lines = fh.read().split("\n")
    except OSError as exc:
        sys.stderr.write("fire-transcript.py: cannot read %s: %s\n" % (argv[1], exc))
        return 2
    plain = []
    steps = []
    result_text = None
    events = 0
    for raw in lines:
        line = raw.rstrip("\r")
        if not line.strip():
            continue
        if not line.lstrip().startswith("{"):
            plain.append(line)
            continue
        try:
            event = json.loads(line)
        except ValueError:
            # the kill came mid-write, or a plain line that starts with a brace: keep it as text
            plain.append(line)
            continue
        if not isinstance(event, dict):
            continue
        events += 1
        kind = event.get("type")
        if kind == "assistant":
            steps.extend(text_blocks(event.get("message")))
        elif kind == "result":
            text = event.get("result")
            if text is None or text == "":
                # an error result carries its text under errors/error, or nothing: say what the subtype was
                errors = event.get("errors") or event.get("error") or ""
                if isinstance(errors, list):
                    errors = " ".join(str(e) for e in errors)
                text = str(errors) if errors else "(result event without text: subtype %s)" % event.get("subtype", "?")
            result_text = str(text)
    out = sys.stdout
    for line in plain:
        out.write(line + "\n")
    if result_text is not None:
        out.write(result_text.rstrip("\n") + "\n")
    else:
        out.write("TRANSCRIPT CUT before the result event: %d events read\n" % events)
        for step in steps[-TAIL_STEPS:]:
            out.write(step + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
