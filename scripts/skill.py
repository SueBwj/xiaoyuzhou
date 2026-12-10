#!/usr/bin/env python3
import argparse
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "rust/xyz-axi/src/skill_guidance.md"
TARGET = ROOT / "skills/xiaoyuzhou/SKILL.md"
HEADER = """---
name: xiaoyuzhou
description: Discover the xyz-axi interface for Xiaoyuzhou authentication, inbox updates, recommendations, listening history, stats, playback queue, progress updates, episode details, primary comments, and local or remote transcripts.
---

"""


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    generated = HEADER + SOURCE.read_text(encoding="utf-8")
    if args.check:
        if not TARGET.is_file() or TARGET.read_text(encoding="utf-8") != generated:
            print("Skill is stale; run python scripts/skill.py", file=sys.stderr)
            return 1
    else:
        TARGET.write_bytes(generated.encode("utf-8"))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
