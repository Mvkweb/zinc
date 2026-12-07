#!/usr/bin/env python3
"""Merge Nix-declared keys into a *writable* zinc config, leaving the rest alone.

usage: zinc-merge.py <config-path> <spec.json>

spec.json: {"version": int|null, "settings": [{"key": str, "values": [str], "list": bool}]}

- A key declared in Nix replaces its active line in place (comments, ordering and
  every key Nix does not mention are untouched). Missing keys are appended.
- List keys (palette) match entries by index, so `palette = 3=#..` only replaces
  entry 3.
- An old symlink (from the immutable mode) is turned into a regular file first.
- `config-version` is only written when the file is created.
"""
import json
import os
import re
import sys

LINE = re.compile(r"^\s*([^#/=\s][^=]*?)\s*=\s*(.*?)\s*$")


def norm(k):
    return k.strip().lower().replace("_", "-")


def active(line):
    t = line.strip()
    if not t or t.startswith("#") or t.startswith("//"):
        return None
    m = LINE.match(line)
    return (m.group(1), m.group(2)) if m else None


def entry_id(v):
    """Identity of a list entry: the index before `=` (decimal/0x), else the text."""
    if "=" in v:
        head = v.split("=", 1)[0].strip()
        try:
            return str(int(head, 0))
        except ValueError:
            return head
    return v.strip()


def merge_key(lines, key, new, match):
    idx = [i for i, l in enumerate(lines) if (a := active(l)) and norm(a[0]) == norm(key) and match(a[1])]
    if not idx:
        lines.append(new)
        return
    lines[idx[0]] = new
    for i in reversed(idx[1:]):
        del lines[i]


def main():
    path, spec_path = sys.argv[1], sys.argv[2]
    with open(spec_path) as f:
        spec = json.load(f)

    if os.path.islink(path):
        with open(path) as f:  # follows the link
            data = f.read()
        os.unlink(path)
        with open(path, "w") as f:
            f.write(data)
        os.chmod(path, 0o644)

    if os.path.exists(path):
        with open(path) as f:
            original = f.read()
    else:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        original = "# Zinc configuration (keys declared in Home Manager are kept in sync)\n"
        if spec.get("version"):
            original += "config-version = %d\n" % spec["version"]

    lines = original.splitlines()

    for s in spec["settings"]:
        key = s["key"]
        if s["list"]:
            for v in s["values"]:
                want = entry_id(v)
                merge_key(lines, key, "%s = %s" % (key, v), lambda cur, w=want: entry_id(cur) == w)
        else:
            merge_key(lines, key, "%s = %s" % (key, s["values"][0]), lambda cur: True)

    result = "\n".join(lines) + "\n"
    if result == original:
        return  # nothing to do: no write, no needless live-reload
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(result)
    os.replace(tmp, path)  # atomic, same pattern zinc's own writer uses


main()
