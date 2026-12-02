"""Offline, Studio-like access to scripts inside a saved .rbxlx place or .rbxmx model.

Reading streams the XML with SAX, so large dumps are never loaded whole. Writing always creates a
NEW file through patch_cutscene_place.patch_place; the original is never modified in place.
Paths use the same form as the live bridge: "game.Service.Folder.Script" (the "game." prefix is
optional). Instance names containing dots are reported as ambiguous and cannot be written.
"""

import json
import tempfile
from pathlib import Path
from typing import Callable

from patch_cutscene_place import SCRIPT_CLASSES, LexicalHandler, canonical_path, parse_xml, patch_place

MAX_SOURCE_CHARS = 16 * 1024 * 1024


class ScriptCollector(LexicalHandler):
    """Collects script paths, and the Source text of scripts accepted by ``want_source``."""

    def __init__(self, want_source: Callable[[str], bool] | None = None):
        super().__init__()
        self.want_source = want_source
        self.elements: list[str] = []
        self.items: list[dict] = []
        self.capture_name: int | None = None
        self.capture_source: int | None = None
        self.scripts: list[dict] = []

    def startElement(self, name, attrs):
        parent = self.elements[-1] if self.elements else None
        if name == "Item" and parent in ("roblox", "Item"):
            if len(self.items) >= 2048:
                raise ValueError("Instance depth exceeds 2048")
            class_name = attrs.get("class", "")
            self.items.append({"class": class_name, "name": class_name, "source": None, "length": 0,
                               "disabled": None})
        elif self.items and parent == "Properties":
            prop = attrs.get("name")
            if prop == "Name" and name == "string":
                self.capture_name = len(self.elements) + 1
                self.items[-1]["name"] = ""
            elif prop == "Source" and name == "ProtectedString" and self.items[-1]["class"] in SCRIPT_CLASSES:
                self.capture_source = len(self.elements) + 1
                self.items[-1]["source"] = []
        self.elements.append(name)

    def characters(self, text):
        if self.capture_name is not None:
            self.items[-1]["name"] += text
        elif self.capture_source is not None:
            item = self.items[-1]
            item["length"] += len(text)
            if item["length"] > MAX_SOURCE_CHARS:
                raise ValueError("Script source exceeds 16 MiB")
            item["source"].append(text)

    def endElement(self, name):
        if self.capture_name == len(self.elements):
            self.capture_name = None
        if self.capture_source == len(self.elements):
            self.capture_source = None
        if name == "Item" and len(self.elements) >= 2 and self.elements[-2] in ("roblox", "Item"):
            item = self.items[-1]
            if item["class"] in SCRIPT_CLASSES:
                frames = self.items[1:] if self.items[0]["class"] == "DataModel" else self.items
                parts = [frame["name"] for frame in frames]
                path = "game." + ".".join(parts)
                entry = {"path": path, "class": item["class"], "length": item["length"],
                         "ambiguous": any("." in part or not part for part in parts)}
                if item["source"] is not None and self.want_source and self.want_source(path):
                    entry["source"] = "".join(item["source"])
                self.scripts.append(entry)
            self.items.pop()
        self.elements.pop()


def _place(path: str | Path) -> Path:
    place = Path(path).expanduser().resolve(strict=True)
    if not place.is_file():
        raise ValueError(f"Not a file: {place}")
    with place.open("rb") as handle:
        head = handle.read(64)
    if head.startswith(b"<roblox!"):
        raise ValueError("Binary .rbxl/.rbxm is not supported; save the place as XML (.rbxlx)")
    return place


def list_scripts(place_path: str | Path, query: str = "", limit: int = 5000) -> dict:
    collector = ScriptCollector()
    parse_xml(_place(place_path), collector)
    needle = query.lower()
    scripts = [entry for entry in collector.scripts if not needle or needle in entry["path"].lower()]
    return {"count": len(scripts), "truncated": len(scripts) > limit, "scripts": scripts[:limit]}


def read_scripts(place_path: str | Path, script_paths: list[str]) -> dict[str, dict]:
    wanted = {canonical_path(path) for path in script_paths}
    collector = ScriptCollector(lambda path: path in wanted)
    parse_xml(_place(place_path), collector)
    found: dict[str, dict] = {}
    for entry in collector.scripts:
        if entry["path"] in wanted:
            if entry["path"] in found:
                raise ValueError(f"Duplicate script path in place: {entry['path']}")
            found[entry["path"]] = entry
    missing = sorted(wanted - found.keys())
    if missing:
        raise ValueError("Script paths not found: " + ", ".join(missing))
    return found


def unique_output(place: Path) -> Path:
    for index in range(1, 1000):
        candidate = place.with_name(f"{place.stem}_edited{'' if index == 1 else '_' + str(index)}{place.suffix}")
        if not candidate.exists():
            return candidate
    raise FileExistsError("No free output filename")


def write_scripts(place_path: str | Path, sources: dict[str, str], output_path: str | Path | None = None) -> dict:
    """Write a NEW place with the given script Sources replaced; returns the output path."""
    if not sources:
        raise ValueError("No script sources given")
    place = _place(place_path)
    output = Path(output_path).expanduser() if output_path else unique_output(place)
    with tempfile.TemporaryDirectory(prefix="mcp-place-") as temporary:
        root = Path(temporary)
        mapping = {}
        for index, (script_path, source) in enumerate(sources.items()):
            if not isinstance(source, str):
                raise ValueError(f"Source for {script_path} must be a string")
            filename = f"{index}.luau"
            (root / filename).write_text(source, encoding="utf-8", newline="")
            mapping[canonical_path(script_path)] = filename
        mapping_path = root / "mapping.json"
        mapping_path.write_text(json.dumps(mapping), encoding="utf-8")
        return patch_place(place, mapping_path, output)
