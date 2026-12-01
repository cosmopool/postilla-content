"""Converts stories/<slug>.txt (the old source format, docs/CONTRACT.md) into a story folder for
postilla-backend's CLI: <out>/<slug>/story.json (postilla-backend docs/specification.md, Story
folder). Keeps the uuid; the Italian and the Portuguese become translations it and pt-BR.

    python3 tools/story_txt_to_json.py --author verga --out ../postilla-backend/stories stories/la-lupa-parte-prima.txt
"""
import argparse
import json
import pathlib
import sys

LEVELS = {"A1": 1, "A2": 2, "B1": 3, "B2": 4, "C1": 5, "C2": 6}


def parse(text: str, name: str) -> dict:
    head, _, body = text.partition("\n\n")
    h = {}
    for line in head.splitlines():
        key, sep, value = line.partition(":")
        if not sep:
            sys.exit(f"{name}: header line without ':': {line!r}")
        h[key.strip()] = value.strip()
    it, pt = [], []
    for block in body.strip().split("\n\n"):
        lines = [l.strip() for l in block.splitlines() if l.strip()]
        if "--" not in lines:
            sys.exit(f"{name}: paragraph without '--': {lines[:1]}")
        cut = lines.index("--")
        a, b = lines[:cut], lines[cut + 1:]
        if not a or len(a) != len(b):
            sys.exit(f"{name}: paragraph with {len(a)} Italian and {len(b)} Portuguese sentences: {a[:1]}")
        it.append(a)
        pt.append(b)
    for key in ("uuid", "title", "subtitle", "title_pt", "subtitle_pt", "genre"):
        if not h.get(key):
            sys.exit(f"{name}: header {key!r} missing (title_pt and subtitle_pt: the Portuguese title and subtitle)")
    if h.get("level") not in LEVELS:
        sys.exit(f"{name}: level {h.get('level')!r} is not A1–C2")
    return {"h": h, "it": it, "pt": pt}


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("files", nargs="+", type=pathlib.Path)
    ap.add_argument("--out", required=True, type=pathlib.Path, help="the backend's stories/ folder")
    ap.add_argument("--author", default="", help="author id; needed for an adaptation")
    ap.add_argument("--license", default="public-domain")
    ap.add_argument("--adapted", type=int, default=1)
    ap.add_argument("--tag", action="append", default=[], help="tag id, repeatable")
    args = ap.parse_args()
    if args.adapted and not args.author:
        sys.exit("--adapted 1 needs --author (story.json rule 5)")
    for f in args.files:
        s = parse(f.read_text(encoding="utf-8"), str(f))
        h = s["h"]
        story = {
            "id": h["uuid"],
            "level": LEVELS[h["level"]],
            "genre": h["genre"],
            "tags": args.tag,
            "work": h.get("work", ""),
            "part": int(h.get("part", "0")),
            "author": args.author,
            "adapted": args.adapted,
            "license": args.license,
            "translations": {
                "it": {"title": h["title"], "subtitle": h["subtitle"], "paragraphs": s["it"]},
                "pt-BR": {"title": h["title_pt"], "subtitle": h["subtitle_pt"], "paragraphs": s["pt"]},
            },
        }
        folder = args.out / f.stem
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "story.json").write_text(json.dumps(story, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        print(f"{f} → {folder / 'story.json'}: {len(s['it'])} paragraphs, {sum(map(len, s['it']))} sentences")


if __name__ == "__main__":
    main()
