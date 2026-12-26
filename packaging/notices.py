"""Collect attribution from the exact Cargo packages resolved for the Mac bundle."""

import json
import sys
from collections import defaultdict
from pathlib import Path


def read_notice(path: Path) -> str:
    return path.read_text(encoding="utf-8", errors="replace").strip()


def crate_notices(package: dict) -> list[Path]:
    folder = Path(package["manifest_path"]).parent
    files = {file for file in folder.iterdir() if file.is_file()
             and file.name.upper().startswith(("LICENSE", "LICENCE", "COPYING", "COPYRIGHT", "NOTICE", "UNLICENSE"))}
    if package["license_file"]:
        files.add(folder / package["license_file"])
    for subfolder in (folder / "licenses", folder / "LICENSES"):
        if subfolder.is_dir():
            files.update(file for file in subfolder.iterdir() if file.is_file() and not file.name.startswith("."))
    return sorted(file for file in files if file.is_file())


def main() -> None:
    manifest, font_directory, destination = map(Path, sys.argv[1:])
    metadata = json.loads(manifest.read_text(encoding="utf-8"))
    resolved = {node["id"] for node in metadata["resolve"]["nodes"]}
    packages = sorted((p for p in metadata["packages"] if p["source"] and p["id"] in resolved),
                      key=lambda p: (p["name"], p["version"]))
    notices: dict[str, list[str]] = defaultdict(list)
    report = ["QUILLFRAME — THIRD-PARTY NOTICES", "================================", "",
              "Quillframe embeds the official Typst Rust engine and the assets distributed with it.",
              "https://github.com/typst/typst • https://github.com/typst/typst-assets", "",
              "RUST DEPENDENCIES (INCLUDING BUILD-TIME DEPENDENCIES)", ""]
    for package in packages:
        label = f'{package["name"]} {package["version"]}'
        license_name = package["license"] or package["license_file"] or "see upstream"
        source = package["repository"] or f'https://crates.io/crates/{package["name"]}/{package["version"]}'
        report += [f"{label}: {license_name}", f"  {source}"]
        for path in crate_notices(package):
            text = read_notice(path)
            if text:
                notices[text].append(f"{label} ({path.name})")
    for text, labels in notices.items():
        report += ["", "-" * 72, "Distributed with:", *labels, "", text]
    report += ["", "=" * 72, "BUNDLED FONT NOTICES", "",
               "CMU Serif (Computer Modern Unicode 0.7.0) by Andrey V. Panov, unmodified:",
               "https://ctan.org/pkg/cm-unicode • https://cm-unicode.sourceforge.io/"]
    for path in sorted(font_directory.iterdir()):
        if path.is_file() and not path.name.startswith("."):
            report += ["", "-" * 72, path.name, "", read_notice(path)]
    destination.write_text("\n".join(report) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
