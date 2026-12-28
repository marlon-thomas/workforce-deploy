#!/usr/bin/env python3
"""check-workflow-inputs.py - no `${{ ... }}` expression inside a script GitHub runs.

GitHub pastes an expression's value into a script before the script runs, so a dispatch input, an event field or a
step output placed there runs as code with the job's token (Workforce issue 678: bump-test-pin put its `version` input
into `sed` and `git commit` in a job that can push to main). Values reach a script through `env:` instead, where the
script reads them as data. GitHub expands expressions in comments too, so those count.

A script is the value of a `run:` key (a step's shell script), a `shell:` key (the command that runs it) or a
`script:` key (actions/github-script's JavaScript), in a workflow or a composite action, written as a block, folded,
inline or continued plain scalar, with the key quoted or not, as an explicit key, in a one-line `{ ... }` step, or as
an alias (`run: *name`, refused outright because its text is elsewhere). `defaults: run:` holds settings, not a
script; only its `shell:` is checked. It guards against honest mistakes, not deliberate
evasion: a YAML escape such as `\\x24{{` is not decoded. Run by bin/ci-validate.sh; no YAML library needed.

    python3 -I bin/check-workflow-inputs.py .github/workflows/*.yml [path/to/action.yml ...]
"""
import re
import sys

# `run:` / `script:` / `shell:`, after an optional list dash or explicit-key marker, the key optionally quoted, spaces allowed
# before the colon.
SCRIPT_KEY = re.compile(r"""^(\s*)((?:-|\?)\s+)?(["']?)(run|script|shell)\3\s*:(?:\s|$)(.*)$""")
# The explicit-key form split over two lines: `? run` then `: <script>` under it.
EXPLICIT_KEY = re.compile(r"""^(\s*)(-\s+)?\?\s+(["']?)(run|script|shell)\3\s*$""")
# A one-line flow mapping step holding a script key: `- { name: x, run: "..." }`.
FLOW_SCRIPT = re.compile(r"""\{[^#]*["']?\b(run|script|shell)["']?\s*:""")
MAPPING_KEY = re.compile(r"""^\s*["']?[A-Za-z0-9_-]+["']?\s*:(\s|$)""")


def indent(line):
    return len(line) - len(line.lstrip(" "))


def problems(path):
    with open(path, encoding="utf-8") as f:
        lines = f.read().replace("\r\n", "\n").split("\n")
    found = []

    def refuse(n, why):
        found.append(f"{path}:{n + 1}: {why}")

    i = 0
    while i < len(lines):
        line = lines[i]
        x = EXPLICIT_KEY.match(line)
        if x:
            col = len(x.group(1)) + len(x.group(2) or "")
            j = i + 1
            while j < len(lines) and (not lines[j].strip() or indent(lines[j]) > col
                                      or (indent(lines[j]) == col and lines[j].lstrip().startswith(":"))):
                if "${{" in lines[j]:
                    refuse(j, f"an expression inside a {x.group(4)}: script; pass it through env: instead")
                j += 1
            i = j
            continue
        m = SCRIPT_KEY.match(line)
        if not m:
            if "${{" in line and FLOW_SCRIPT.search(line):
                refuse(i, "an expression in a one-line step's script; pass it through env: instead")
            i += 1
            continue
        key_col = len(m.group(1)) + len(m.group(2) or "")
        value = m.group(5).strip()
        body = [(i, value)]
        j = i + 1
        # The script is the rest of the key's line plus every following line indented deeper than the key (a block
        # scalar, or a plain scalar continued); blank lines inside it belong to it.
        while j < len(lines):
            nxt = lines[j]
            if nxt.strip() and indent(nxt) <= key_col:
                break
            body.append((j, nxt))
            j += 1
        if value.startswith("*"):
            refuse(i, f"{m.group(4)}: is an alias, whose text this check cannot see; write the script out")
        elif value == "" and len(body) > 1 and MAPPING_KEY.match(next((t for _, t in body[1:] if t.strip()), "")):
            i += 1  # a mapping (`defaults: run:`), not a script: look inside it, where `shell:` is one
            continue
        else:
            for n, text in body:
                if "${{" in text:
                    refuse(n, f"an expression inside a {m.group(4)}: script; pass it through env: instead")
        i = j
    return found


def main(paths):
    if not paths:
        print("usage: check-workflow-inputs.py WORKFLOW-OR-ACTION...", file=sys.stderr)
        return 2
    found = [p for path in paths for p in problems(path)]
    for p in found:
        print(p)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
