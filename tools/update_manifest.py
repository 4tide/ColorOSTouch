"""Write update.json for a published release tag (run in a checkout with tags)."""

import argparse
import json
from pathlib import Path
import re
import subprocess


ROOT = Path(__file__).resolve().parents[1]


def read_prop(tag):
    return subprocess.check_output(
        ["git", "show", f"{tag}:module/module.prop"], cwd=ROOT, text=True, encoding="utf-8"
    )


def build_manifest(tag, repository, prop):
    version = re.search(r"^version=(\d+\.\d+\.\d+)$", prop, re.MULTILINE)
    code = re.search(r"^versionCode=([1-9]\d*)$", prop, re.MULTILINE)
    if not version or not code:
        raise ValueError("tag module.prop needs a version and positive versionCode")
    if tag != f"v{version[1]}":
        raise ValueError(f"tag {tag} does not match module.prop version {version[1]}")
    return {
        "version": tag,
        "versionCode": int(code[1]),
        "zipUrl": f"https://github.com/{repository}/releases/download/{tag}/ColorOSTouch-v{version[1]}.zip",
        "changelog": f"https://github.com/{repository}/releases/tag/{tag}",
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag")
    parser.add_argument("--repository", default="4tide/ColorOSTouch")
    parser.add_argument("--output", type=Path, default=ROOT / "update.json")
    args = parser.parse_args()
    manifest = build_manifest(args.tag, args.repository, read_prop(args.tag))
    output = args.output
    current = None
    if output.exists():
        try:
            current = json.loads(output.read_text(encoding="utf-8"))
        except json.JSONDecodeError:
            current = None
    if (
        isinstance(current, dict)
        and isinstance(current.get("versionCode"), int)
        and current["versionCode"] > manifest["versionCode"]
    ):
        print(f"Keeping newer versionCode={current['versionCode']} in {output}")
        return
    text = json.dumps(manifest, ensure_ascii=False, indent=2) + "\n"
    if output.exists() and output.read_text(encoding="utf-8") == text:
        print(f"{output} is already up to date")
        return
    output.write_text(text, encoding="utf-8", newline="\n")
    print(f"Wrote {output} for {args.tag}")


if __name__ == "__main__":
    main()
