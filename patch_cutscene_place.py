# Built by Olivia — https://discord.gg/ojailbreaks
"""Replace selected Roblox script Sources in a NEW place using two SAX passes.

Mapping JSON is {"game.Service.Folder.Script": "source.luau"}. Relative source
filenames use the mapping's directory, or --source-root. Item Properties must
precede child Items when they contain Name; unsupported ordering fails before
creating output. Comments survive; CDATA becomes equivalent escaped XML text.
"""

import argparse
import json
from dataclasses import dataclass
from pathlib import Path
import xml.sax
from xml.sax.handler import (
    ContentHandler, feature_external_ges, feature_external_pes, property_lexical_handler,
)
from xml.sax.saxutils import XMLGenerator, escape

CHUNK = 64 * 1024
SCRIPT_CLASSES = frozenset({"Script", "ModuleScript", "LocalScript"})
MAX_MAPPING_BYTES = 4 * 1024 * 1024


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"Duplicate JSON key: {key}")
        result[key] = value
    return result


def canonical_path(value):
    if not isinstance(value, str) or not value or any(not part for part in value.split(".")):
        raise ValueError("Script paths must contain nonempty dot-separated names")
    return value if value.startswith("game.") else "game." + value


def load_mapping(mapping_path, source_root=None):
    mapping_path = Path(mapping_path).resolve(strict=True)
    with mapping_path.open("rb") as source:
        raw = source.read(MAX_MAPPING_BYTES + 1)
    if len(raw) > MAX_MAPPING_BYTES:
        raise ValueError("Mapping exceeds 4 MiB")
    mapping = json.loads(raw.decode("utf-8"), object_pairs_hook=unique_object)
    if not isinstance(mapping, dict) or not mapping:
        raise ValueError("Mapping must be a nonempty object of path -> source filename")
    root = Path(source_root).resolve() if source_root is not None else mapping_path.parent
    result = {}
    for key, filename in mapping.items():
        key = canonical_path(key)
        if key in result:
            raise ValueError(f"Duplicate normalized script path: {key}")
        if not isinstance(filename, str) or not filename:
            raise ValueError(f"Source filename must be a string: {key}")
        path = Path(filename)
        path = (path if path.is_absolute() else root / path).resolve(strict=True)
        if not path.is_file():
            raise ValueError(f"Source is not a regular file: {path}")
        result[key] = path
    return result


def fingerprint(path):
    value = path.stat()
    return value.st_dev, value.st_ino, value.st_size, value.st_mtime_ns


def source_chunks(path):
    with path.open("r", encoding="utf-8", newline="") as source:
        while text := source.read(CHUNK):
            for character in text:
                code = ord(character)
                if not (code in (9, 10, 13) or 0x20 <= code <= 0xD7FF
                        or 0xE000 <= code <= 0xFFFD or 0x10000 <= code <= 0x10FFFF):
                    raise ValueError(f"Source contains an invalid XML character U+{code:04X}: {path}")
            yield text


class LexicalHandler(ContentHandler):
    def startDTD(self, name, public_id, system_id):
        raise ValueError("DOCTYPE/entity declarations are not supported")

    def endDTD(self):
        pass

    def startEntity(self, name):
        pass

    def endEntity(self, name):
        pass

    def startCDATA(self):
        pass

    def endCDATA(self):
        pass

    def comment(self, text):
        pass


def parse_xml(path, handler):
    parser = xml.sax.make_parser()
    for feature in (feature_external_ges, feature_external_pes):
        try:
            parser.setFeature(feature, False)
        except (xml.sax.SAXNotRecognizedException, xml.sax.SAXNotSupportedException):
            pass
    parser.setContentHandler(handler)
    parser.setProperty(property_lexical_handler, handler)
    with path.open("rb") as source:
        parser.parse(source)


@dataclass
class Item:
    ordinal: int
    class_name: str
    name: str
    name_seen: bool = False
    child_started: bool = False
    sources: int = 0


class FindTargets(LexicalHandler):
    def __init__(self, paths):
        super().__init__()
        self.paths = paths
        self.elements = []
        self.items = []
        self.ordinal = 0
        self.capture = None
        self.name_parts = []
        self.name_length = 0
        self.found = {}

    def startElement(self, name, attrs):
        parent = self.elements[-1] if self.elements else None
        if name == "Item" and parent in ("roblox", "Item"):
            if self.items:
                self.items[-1].child_started = True
            if len(self.items) >= 2048:
                raise ValueError("Instance depth exceeds 2048")
            self.ordinal += 1
            class_name = attrs.get("class", "")
            self.items.append(Item(self.ordinal, class_name, class_name))
        elif self.items and parent == "Properties" and attrs.get("name") == "Name":
            if name != "string":
                raise ValueError("Instance Name must be a string property")
            frame = self.items[-1]
            if frame.name_seen or frame.child_started:
                raise ValueError("Duplicate Name or Name property following child Items")
            self.capture = len(self.elements) + 1
            self.name_parts = []
            self.name_length = 0
        elif (self.items and name == "ProtectedString" and parent == "Properties"
              and attrs.get("name") == "Source"):
            self.items[-1].sources += 1
        self.elements.append(name)

    def characters(self, text):
        if self.capture is not None:
            self.name_length += len(text)
            if self.name_length > 4096:
                raise ValueError("Instance name exceeds 4096 characters")
            self.name_parts.append(text)

    def endElement(self, name):
        if self.capture == len(self.elements):
            self.items[-1].name = "".join(self.name_parts)
            self.items[-1].name_seen = True
            self.capture = None
            self.name_parts = []
        if name == "Item" and len(self.elements) >= 2 and self.elements[-2] in ("roblox", "Item"):
            frame = self.items[-1]
            frames = self.items[1:] if self.items[0].class_name == "DataModel" else self.items
            parts = [item.name for item in frames]
            path = "game." + ".".join(parts)
            if path in self.paths:
                if any("." in part or not part for part in parts):
                    raise ValueError(f"Ambiguous path contains a dotted or empty Instance name: {path}")
                if path in self.found:
                    raise ValueError(f"Duplicate Instance path: {path}")
                if frame.class_name not in SCRIPT_CLASSES:
                    raise ValueError(f"Target is not a script: {path} ({frame.class_name})")
                if frame.sources != 1:
                    raise ValueError(f"Expected one ProtectedString Source at {path}; found {frame.sources}")
                self.found[path] = frame.ordinal
            self.items.pop()
        self.elements.pop()


class EscapedGenerator(XMLGenerator):
    def characters(self, text):
        # XML normalizes literal CR on parsing; a reference preserves Source CRLF.
        self._write(escape(text, {"\r": "&#13;"}))


class ReplaceSources(LexicalHandler):
    def __init__(self, output, replacements):
        super().__init__()
        self.writer = EscapedGenerator(output, encoding="utf-8", short_empty_elements=False)
        self.output = output
        self.replacements = replacements
        self.elements = []
        self.items = []
        self.ordinal = 0
        self.suppressed = None
        self.changed = 0

    def startDocument(self):
        self.writer.startDocument()

    def endDocument(self):
        self.writer.endDocument()

    def startElement(self, name, attrs):
        parent = self.elements[-1] if self.elements else None
        self.elements.append(name)
        if self.suppressed is not None:
            return
        if name == "Item" and parent in ("roblox", "Item"):
            self.ordinal += 1
            self.items.append(self.ordinal)
        self.writer.startElement(name, attrs)
        if (name == "ProtectedString" and parent == "Properties" and attrs.get("name") == "Source"
                and self.items and self.items[-1] in self.replacements):
            for text in source_chunks(self.replacements[self.items[-1]]):
                self.writer.characters(text)
            self.changed += 1
            self.suppressed = len(self.elements)

    def endElement(self, name):
        if self.suppressed is not None:
            if self.suppressed == len(self.elements):
                self.writer.endElement(name)
                self.suppressed = None
        else:
            self.writer.endElement(name)
            if name == "Item" and len(self.elements) >= 2 and self.elements[-2] in ("roblox", "Item"):
                self.items.pop()
        self.elements.pop()

    def characters(self, text):
        if self.suppressed is None:
            self.writer.characters(text)

    def processingInstruction(self, target, data):
        if self.suppressed is None:
            self.writer.processingInstruction(target, data)

    def comment(self, text):
        if self.suppressed is None:
            self.output.write("<!--" + text + "-->")


def patch_place(input_path, mapping_path, output_path, source_root=None):
    original = Path(input_path).resolve(strict=True)
    destination = Path(output_path).absolute()
    if destination.resolve() == original:
        raise ValueError("Output must be different from the original place")
    if destination.exists() or destination.is_symlink():
        raise FileExistsError(f"Output already exists: {destination}")
    mapping = load_mapping(mapping_path, source_root)
    original_fingerprint = fingerprint(original)
    source_fingerprints = {path: fingerprint(path) for path in mapping.values()}
    for path in source_fingerprints:
        for _ in source_chunks(path):
            pass
    finder = FindTargets(mapping)
    parse_xml(original, finder)
    missing = sorted(mapping.keys() - finder.found.keys())
    if missing:
        raise ValueError("Missing script paths: " + ", ".join(missing))
    replacements = {finder.found[key]: path for key, path in mapping.items()}
    created = False
    try:
        with destination.open("x", encoding="utf-8", newline="") as output:
            created = True
            transformer = ReplaceSources(output, replacements)
            parse_xml(original, transformer)
            if transformer.changed != len(mapping):
                raise ValueError("Replacement count changed between XML passes")
            if fingerprint(original) != original_fingerprint:
                raise ValueError("Original place changed while patching")
            if any(fingerprint(path) != stamp for path, stamp in source_fingerprints.items()):
                raise ValueError("A source file changed while patching")
    except BaseException:
        if created:
            destination.unlink(missing_ok=True)
        raise
    return {"output": str(destination), "replaced_scripts": transformer.changed}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", required=True, type=Path)
    parser.add_argument("--mapping", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--source-root", type=Path)
    arguments = parser.parse_args()
    try:
        result = patch_place(arguments.input, arguments.mapping, arguments.output, arguments.source_root)
    except (OSError, ValueError, xml.sax.SAXException) as error:
        parser.exit(1, f"Patch failed: {error}\n")
    print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    main()
