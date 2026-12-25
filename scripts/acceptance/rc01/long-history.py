#!/usr/bin/env python3
"""Create one text-only ChatInterchange v1 fixture in a NEW evidence directory."""

import hashlib
import json
import os
import re
import sys
from pathlib import Path


def fixture():
    messages = []
    for turn in range(1, 301):
        messages.append({"role": "user", "content": f"RC01Q{turn:03} What color is tile {turn:03}?"})
        color = ("blue", "green", "red")[turn % 3]
        messages.append({"role": "assistant", "content": f"RC01A{turn:03} Tile {turn:03} is {color}."})
    data = {"format": "openai-messages", "version": 1, "messages": messages}
    return (json.dumps(data, separators=(",", ":")) + "\n").encode("utf-8")


def create(directory, data):
    # Pin every directory, including the mount. Never create a missing parent.
    path = Path(directory)
    root = Path("/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-REL-01")
    if (path.parent.parent.parent != root or path.parent.name != "evidence"
            or not re.fullmatch(r"run-[0-9]{8}-[A-Za-z0-9-]+", path.parent.parent.name)
            or not re.fullmatch(r"d16-[A-Za-z0-9-]+", path.name)):
        raise SystemExit("expected absolute D-REL-01/run-YYYYMMDD-*/evidence/d16-<new-tag>")
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    fd = os.open("/", flags)
    try:
        for component in path.parent.parts[1:]:
            parent = fd
            fd = os.open(component, flags, dir_fd=parent)
            previous = os.fstat(parent).st_dev
            os.close(parent)
            changed = os.fstat(fd).st_dev != previous
            if component != "Volumes" and changed != (component == "CodexProjects"):
                raise SystemExit("unexpected mount boundary")
        os.mkdir(path.name, 0o700, dir_fd=fd)
        child = os.open(path.name, flags, dir_fd=fd)
        try:
            if os.fstat(child).st_dev != os.fstat(fd).st_dev:
                raise SystemExit("unexpected fixture mount")
            name = "RC01-I012-300.json"
            out = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                          0o600, dir_fd=child)
            with os.fdopen(out, "wb") as stream:
                stream.write(data)
                stream.flush()
                os.fsync(stream.fileno())
        finally:
            os.close(child)
    finally:
        os.close(fd)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: long-history.py /Volumes/CodexProjects/.../evidence/d16-<new-tag>")
    payload = fixture()
    create(sys.argv[1], payload)
    print(json.dumps({"turns": 300, "messages": 600, "sha256": hashlib.sha256(payload).hexdigest()}))
