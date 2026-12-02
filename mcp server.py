import argparse
import asyncio
import base64
import difflib
import json
import re
from pathlib import Path
from typing import Any

import websockets
from mcp.server.fastmcp import FastMCP

import place_file as rbxlx

mcp = FastMCP("roblox-executor-bridge")
CONNECTED_CLIENT: Any = None
PENDING_REQUESTS: dict[str, asyncio.Future] = {}
UPLOAD_BUFFERS: dict[str, dict[int, bytes]] = {}
REQUEST_COUNTER = 0
BRIDGE_PORT = 8765

BASE_DIR = Path(__file__).resolve().parent
DUMP_DIR = BASE_DIR / "roblox_dumps"
ANIM_DIR = DUMP_DIR / "animations"
PLACE_DIR = DUMP_DIR / "places"
SCRIPTS_DIR = DUMP_DIR / "scripts"

def parse_bridge_port(value: str) -> int:
    try:
        port = int(value)
    except ValueError as exc:
        raise argparse.ArgumentTypeError("port must be an integer from 1 to 65535") from exc
    if not 1 <= port <= 65535:
        raise argparse.ArgumentTypeError("port must be an integer from 1 to 65535")
    return port


for directory in (DUMP_DIR, ANIM_DIR, PLACE_DIR, SCRIPTS_DIR):
    if directory.resolve() != directory:
        raise RuntimeError("Dump directory is redirected")
    directory.mkdir(parents=True, exist_ok=True)


def dump_file_path(directory: Path, filename: str) -> Path:
    device_stem = filename.partition(".")[0].upper()
    if (
        not re.fullmatch(r"[A-Za-z0-9_.-]+", filename)
        or filename.endswith(".")
        or re.fullmatch(r"CON|PRN|AUX|NUL|(?:COM|LPT)[1-9]", device_stem)
    ):
        raise ValueError("Invalid dump filename")

    path = directory / filename
    if path.resolve() != path:
        raise ValueError("Dump path is redirected")
    return path


async def ws_handler(websocket: Any) -> None:
    global CONNECTED_CLIENT
    CONNECTED_CLIENT = websocket
    SCRIPT_CACHE.clear()
    try:
        async for raw_message in websocket:
            data = json.loads(raw_message)
            msg_type = data.get("type", "response")

            if msg_type == "file_chunk":
                transfer_id = data["transfer_id"]
                chunk_idx = int(data["index"])
                chunk_bytes = base64.b64decode(data["data"])
                UPLOAD_BUFFERS.setdefault(transfer_id, {})[chunk_idx] = chunk_bytes
                continue

            req_id = data.get("id")
            if req_id and req_id in PENDING_REQUESTS:
                fut = PENDING_REQUESTS.pop(req_id)
                if not fut.done():
                    fut.set_result(data)
    except websockets.ConnectionClosed:
        pass
    finally:
        if CONNECTED_CLIENT == websocket:
            CONNECTED_CLIENT = None


async def send_command(action: str, payload: dict[str, Any] | None = None, timeout: float = 30.0) -> dict[str, Any]:
    global REQUEST_COUNTER
    if CONNECTED_CLIENT is None:
        raise RuntimeError(
            f"Roblox executor WebSocket client is not connected on ws://127.0.0.1:{BRIDGE_PORT}. "
            "Check the bridge script and its configured WebSocket address."
        )

    REQUEST_COUNTER += 1
    req_id = str(REQUEST_COUNTER)
    loop = asyncio.get_running_loop()
    fut = loop.create_future()
    PENDING_REQUESTS[req_id] = fut

    message = json.dumps({"id": req_id, "action": action, "payload": payload or {}})
    await CONNECTED_CLIENT.send(message)

    try:
        result = await asyncio.wait_for(fut, timeout=timeout)
        if result.get("error"):
            error = str(result["error"])
            if error.startswith("Unknown action"):
                error += (" - this bridge client is older than the server; run the current"
                          " bridge_client_pc_v2.luau (the Android client supports only the original seven actions)")
            raise RuntimeError(error)
        return result.get("data", {})
    finally:
        PENDING_REQUESTS.pop(req_id, None)


def assemble_transfer(transfer_id: str, total_chunks: int, out_path: Path) -> int:
    chunks_map = UPLOAD_BUFFERS.pop(transfer_id, {})
    if len(chunks_map) != total_chunks or total_chunks == 0:
        raise RuntimeError(f"Incomplete chunked transfer: got {len(chunks_map)}/{total_chunks}")
    with out_path.open("wb") as f:
        for idx in range(total_chunks):
            f.write(chunks_map[idx])
    return out_path.stat().st_size


@mcp.tool()
async def get_place_info() -> str:
    """Возвращает PlaceId, GameId, JobId, имя локального игрока и список корневых сервисов."""
    data = await send_command("get_info", {}, timeout=10.0)
    return json.dumps(data, ensure_ascii=False, indent=2)


@mcp.tool()
async def get_place_tree(root_path: str = "game", max_depth: int = 3) -> str:
    """Возвращает иерархию объектов плейса от указанного пути (например, 'game.Workspace')."""
    data = await send_command("get_tree", {"root": root_path, "depth": max_depth}, timeout=20.0)
    return json.dumps(data, ensure_ascii=False, indent=2)


@mcp.tool()
async def search_instances(query: str, class_filter: str = "", root_path: str = "game", limit: int = 100) -> str:
    """Ищет объекты в плейсе по подстроке имени и/или ClassName (например, Animation, RemoteEvent, ModuleScript)."""
    data = await send_command(
        "search",
        {"query": query, "class_filter": class_filter, "root": root_path, "limit": limit},
        timeout=20.0
    )
    return json.dumps(data, ensure_ascii=False, indent=2)


@mcp.tool()
async def execute_luau(code: str) -> str:
    """Выполняет произвольный Luau-код в контексте инжектора (как командная строка Studio).
    Возвращает `output` (tostring первого результата), `results` (все возвращённые значения в типизированном
    JSON) и `prints` (вывод print/warn этого кода, если исполнитель поддерживает setfenv)."""
    data = await send_command("exec", {"code": code}, timeout=30.0)
    return json.dumps(data, ensure_ascii=False, indent=2)


@mcp.tool()
async def decompile_script(script_path: str, save_to_disk: bool = True) -> str:
    """Декомпилирует LocalScript или ModuleScript по полному пути и сохраняет .luau файл на ПК."""
    data = await send_command("decompile_script", {"path": script_path}, timeout=45.0)
    source = data.get("source", "")
    saved_path = None
    if save_to_disk and source:
        safe_name = re.sub(r"[^a-zA-Z0-9_.-]", "_", script_path) + ".luau"
        out_file = dump_file_path(SCRIPTS_DIR, safe_name)
        out_file.write_text(source, encoding="utf-8")
        saved_path = str(out_file)

    return json.dumps({
        "path": script_path,
        "saved_to": saved_path,
        "length": len(source),
        "source": source
    }, ensure_ascii=False, indent=2)


@mcp.tool()
async def find_and_dump_animations(search_root: str = "game", save_files: bool = True) -> str:
    """Находит все Animation, выгружает их в .rbxm (если доступно) и сохраняет кейфреймы в .json."""
    data = await send_command("dump_animations", {"root": search_root, "save_files": save_files}, timeout=60.0)
    saved_files = []
    manifest = []

    for item in data.get("animations", []):
        safe_name = re.sub(r"[^a-zA-Z0-9_-]", "_", item.get("name", "anim"))
        asset_id = item.get("asset_id", "unknown")

        if save_files and item.get("rbxm_base64"):
            raw_bytes = base64.b64decode(item["rbxm_base64"])
            rbxm_path = dump_file_path(ANIM_DIR, f"{safe_name}_{asset_id}.rbxm")
            rbxm_path.write_bytes(raw_bytes)
            saved_files.append(str(rbxm_path))

        if save_files and item.get("keyframes"):
            json_path = dump_file_path(ANIM_DIR, f"{safe_name}_{asset_id}.json")
            json_path.write_text(json.dumps(item["keyframes"], indent=2), encoding="utf-8")
            saved_files.append(str(json_path))

        manifest.append({
            "name": item.get("name"),
            "path": item.get("path"),
            "raw_id": item.get("raw_id"),
            "asset_id": asset_id,
            "has_rbxm": bool(item.get("rbxm_base64")),
            "has_keyframes": bool(item.get("keyframes")),
            "fetch_error": item.get("fetch_error")
        })

    return json.dumps({
        "found_count": len(manifest),
        "saved_files": saved_files,
        "animations": manifest
    }, ensure_ascii=False, indent=2)


@mcp.tool()
async def save_full_place(
    file_prefix: str = "place_dump",
    decompile_scripts: bool = True,
    save_terrain: bool = True,
    nil_instances: bool = True
) -> str:
    """Выгружает весь плейс через UniversalSynSaveInstance и сохраняет .rbxlx файл на ПК."""
    data = await send_command(
        "save_place",
        {
            "prefix": file_prefix,
            "decompile": decompile_scripts,
            "terrain": save_terrain,
            "nil_instances": nil_instances
        },
        timeout=300.0
    )

    transfer_id = data.get("transfer_id")
    total_chunks = int(data.get("total_chunks", 0))
    filename = re.sub(r"[^a-zA-Z0-9_.-]", "_", data.get("filename", f"{file_prefix}.rbxlx"))

    out_path = dump_file_path(PLACE_DIR, filename)
    size_bytes = assemble_transfer(transfer_id, total_chunks, out_path)

    return json.dumps({
        "status": "saved",
        "path": str(out_path),
        "size_bytes": size_bytes,
        "place_id": data.get("place_id")
    }, ensure_ascii=False, indent=2)

# ---------------------------------------------------------------------------------------------
# Studio-style tools: browse, read, search and edit scripts; inspect and edit instances; undo.
# Values in property maps use plain JSON for bool/number/string. Other Roblox types are objects:
#   {"$type": "Vector3", "value": [x, y, z]}      {"$type": "CFrame", "value": [x, y, z] or 12 numbers}
#   {"$type": "Color3", "value": [r, g, b]}        (0..1; add "rgb": true for 0..255, or value "#ff8800")
#   {"$type": "UDim2", "value": [xs, xo, ys, yo]}  {"$type": "EnumItem", "value": "Enum.Material.Neon"}
#   {"$type": "Instance", "value": "game.Workspace.Part"}  {"$type": "nil"}
#   also UDim, Vector2, BrickColor, NumberRange, Rect, NumberSequence, ColorSequence, Font.
# Enum properties also accept the item name as a plain string ("Neon").
# ---------------------------------------------------------------------------------------------

SCRIPT_CACHE: dict[str, str] = {}
EDITED_DIR = SCRIPTS_DIR / "edited"
EDITED_DIR.mkdir(parents=True, exist_ok=True)
MAX_LINES_PER_READ = 4000


def to_json(data: Any) -> str:
    return json.dumps(data, ensure_ascii=False, indent=2)


def safe_script_filename(script_path: str) -> str:
    return re.sub(r"[^a-zA-Z0-9_.-]", "_", script_path)[:180] + ".luau"


def number_lines(source: str, start_line: int = 1, end_line: int = 0) -> tuple[str, int, int, int]:
    """Returns (numbered text, total lines, first shown, last shown)."""
    lines = source.splitlines()
    total = len(lines)
    first = max(1, start_line)
    last = total if end_line <= 0 else min(total, end_line)
    if last - first + 1 > MAX_LINES_PER_READ:
        last = first + MAX_LINES_PER_READ - 1
    width = len(str(max(last, 1)))
    shown = [f"{index:>{width}}| {lines[index - 1]}" for index in range(first, last + 1)]
    return "\n".join(shown), total, first, last


def apply_text_edits(source: str, edits: list[dict[str, Any]]) -> str:
    """Applies edits in order. Each edit is either
    {"old_text": str, "new_text": str, "replace_all": bool}  (exact match; must be unique unless replace_all)
    or {"start_line": int, "end_line": int, "new_text": str} (replace an inclusive 1-based line range;
    end_line = start_line - 1 inserts before start_line)."""
    if not edits:
        raise ValueError("edits must be a non-empty list")
    for number, edit in enumerate(edits, 1):
        if not isinstance(edit, dict):
            raise ValueError(f"Edit {number}: must be an object")
        new_text = edit.get("new_text", "")
        if not isinstance(new_text, str):
            raise ValueError(f"Edit {number}: new_text must be a string")
        if "old_text" in edit:
            old_text = edit["old_text"]
            if not isinstance(old_text, str) or old_text == "":
                raise ValueError(f"Edit {number}: old_text must be a non-empty string")
            count = source.count(old_text)
            if count == 0:
                raise ValueError(f"Edit {number}: old_text was not found in the current source")
            if count > 1 and not edit.get("replace_all"):
                raise ValueError(f"Edit {number}: old_text matches {count} places; add context or set replace_all")
            source = source.replace(old_text, new_text) if edit.get("replace_all") else source.replace(old_text, new_text, 1)
        elif "start_line" in edit:
            lines = source.splitlines(keepends=True)
            start = int(edit["start_line"])
            end = int(edit.get("end_line", start))
            if not 1 <= start <= len(lines) + 1 or not start - 1 <= end <= len(lines):
                raise ValueError(f"Edit {number}: line range {start}-{end} is outside 1-{len(lines)}")
            replacement = new_text
            if replacement and not replacement.endswith("\n") and end < len(lines):
                replacement += "\n"
            source = "".join(lines[:start - 1]) + replacement + "".join(lines[end:])
        else:
            raise ValueError(f"Edit {number}: needs old_text or start_line")
    return source


def short_diff(old: str, new: str, name: str, max_lines: int = 200) -> str:
    diff = list(difflib.unified_diff(old.splitlines(), new.splitlines(), f"a/{name}", f"b/{name}", lineterm="", n=2))
    if len(diff) > max_lines:
        diff = diff[:max_lines] + [f"... {len(diff) - max_lines} more diff lines"]
    return "\n".join(diff)


async def fetch_sources(paths: list[str], timeout: float = 45.0) -> dict[str, dict]:
    """Reads scripts in batches; retries entries the client skipped because of its deadline."""
    results: dict[str, dict] = {}
    pending = list(dict.fromkeys(paths))
    while pending:
        batch, pending = pending[:8], pending[8:]
        data = await send_command("read_scripts", {"paths": batch}, timeout=timeout)
        skipped = []
        for requested, entry in zip(batch, data.get("scripts", [])):
            if entry.get("skipped"):
                skipped.append(requested)
                continue
            results[requested] = entry
            if "source" in entry:
                SCRIPT_CACHE[requested] = entry["source"]
                if entry.get("path"):
                    SCRIPT_CACHE[entry["path"]] = entry["source"]
        if skipped and len(skipped) == len(batch):
            # Client could not start any script before its deadline: read them one at a time.
            for requested in skipped:
                single = await send_command("read_scripts", {"paths": [requested]}, timeout=timeout)
                entry = single.get("scripts", [{}])[0]
                results[requested] = entry
                if "source" in entry:
                    SCRIPT_CACHE[requested] = entry["source"]
        else:
            pending = skipped + pending
    return results


def invalidate_cache(*paths: str | None) -> None:
    for path in paths:
        if path:
            SCRIPT_CACHE.pop(path, None)


@mcp.tool()
async def list_scripts(root_path: str = "game", query: str = "", class_filter: str = "",
                       include_nil: bool = False, limit: int = 2000) -> str:
    """Lists Script/LocalScript/ModuleScript objects under root_path (like Studio's Explorer filtered to scripts).
    query filters by substring of the full name; class_filter by class (e.g. "ModuleScript"). include_nil adds
    scripts parented to nil (via getnilinstances/getloadedmodules/getrunningscripts when the executor has them).
    Each entry has an unambiguous `path` and a `ref` ("@ref:N") usable in every other tool."""
    data = await send_command("list_scripts", {"root": root_path, "query": query, "class_filter": class_filter,
                                               "include_nil": include_nil, "limit": limit}, timeout=30.0)
    return to_json(data)


@mcp.tool()
async def read_script(script_path: str, start_line: int = 1, end_line: int = 0, refresh: bool = False,
                      save_to_disk: bool = True) -> str:
    """Opens a script like Studio's script editor: returns its source with line numbers.
    Source priority: the live edited version (after edit_script), the Source property, then decompile.
    Use start_line/end_line (1-based, inclusive; end_line=0 means to the end) for large scripts; at most
    4000 lines are returned per call. Paths can be dotted paths, game.A["Name.With.Dots"] or "@ref:N"."""
    if refresh or script_path not in SCRIPT_CACHE:
        entry = (await fetch_sources([script_path])).get(script_path, {})
        if entry.get("error"):
            raise RuntimeError(entry["error"])
        meta = {key: entry.get(key) for key in ("path", "ref", "class", "origin", "enabled", "run_context",
                                                "edited", "edit_mode", "edit_error") if entry.get(key) is not None}
    else:
        meta = {"path": script_path, "origin": "cache (use refresh=true to re-read)"}
    source = SCRIPT_CACHE.get(script_path, "")
    if save_to_disk and source:
        dump_file_path(SCRIPTS_DIR, safe_script_filename(meta.get("path") or script_path)).write_text(source, encoding="utf-8")
    numbered, total, first, last = number_lines(source, start_line, end_line)
    meta.update({"total_lines": total, "shown": f"{first}-{last}" if total else "0-0"})
    if last < total:
        meta["more"] = f"call again with start_line={last + 1} for the rest"
    return json.dumps(meta, ensure_ascii=False) + "\n" + numbered


@mcp.tool()
async def grep_scripts(pattern: str, root_path: str = "game", regex: bool = False, case_sensitive: bool = False,
                       class_filter: str = "", context_lines: int = 0, max_scripts: int = 300,
                       max_matches: int = 300, refresh: bool = False) -> str:
    """Find in all scripts (Studio's Ctrl+Shift+F): searches the source of every script under root_path.
    Sources are decompiled once and cached for this session; pass refresh=true to re-read them."""
    flags = 0 if case_sensitive else re.IGNORECASE
    matcher = re.compile(pattern if regex else re.escape(pattern), flags)
    listed = await send_command("list_scripts", {"root": root_path, "class_filter": class_filter,
                                                 "limit": max_scripts}, timeout=30.0)
    paths = [item.get("path") or item["ref"] for item in listed.get("scripts", [])]
    if refresh:
        invalidate_cache(*paths)
    missing = [path for path in paths if path not in SCRIPT_CACHE]
    errors = {}
    if missing:
        for path, entry in (await fetch_sources(missing)).items():
            if entry.get("error"):
                errors[path] = entry["error"]
    matches, scripts_with_matches = [], 0
    for path in paths:
        source = SCRIPT_CACHE.get(path)
        if source is None:
            continue
        lines = source.splitlines()
        hit = False
        for index, line in enumerate(lines):
            if matcher.search(line):
                hit = True
                if len(matches) < max_matches:
                    lo, hi = max(0, index - context_lines), min(len(lines), index + context_lines + 1)
                    snippet = "\n".join(f"{n + 1}| {lines[n]}" for n in range(lo, hi)) if context_lines else line.strip()[:300]
                    matches.append({"path": path, "line": index + 1, "text": snippet})
        scripts_with_matches += hit
    return to_json({"scripts_searched": len(paths) - len(errors), "scripts_with_matches": scripts_with_matches,
                    "match_count": len(matches), "truncated": len(matches) >= max_matches,
                    "listing_truncated": listed.get("truncated", False), "matches": matches,
                    "read_errors": errors or None})


@mcp.tool()
async def edit_script(script_path: str, new_source: str | None = None, edits: list[dict[str, Any]] | None = None,
                      mode: str = "auto", prune: bool = False) -> str:
    """Edits a script in the running game, like saving it in Studio's editor.
    Give either new_source (whole script) or edits, a list applied in order to the current source:
      {"old_text": "...", "new_text": "...", "replace_all": false}  - exact text replacement (must be unique), or
      {"start_line": 10, "end_line": 12, "new_text": "..."}          - replace a line range.
    The code is compiled first; a syntax error aborts the edit. mode:
      auto (default) - LocalScripts that run on this client are re-run, ModuleScripts are hot-reloaded,
                       everything else is stored only;
      rerun          - disable the original and run the new source with `script` bound to it;
      hot_reload     - evaluate the new module and patch the already-required table in place (prune removes
                       keys missing from the new version);
      store          - only remember the new source (read_script / grep_scripts / export see it).
    Every edit is saved to roblox_dumps/scripts/edited and can be undone with undo_last_change or revert_script."""
    if (new_source is None) == (edits is None):
        raise ValueError("Pass exactly one of new_source or edits")
    if new_source is None:
        if script_path not in SCRIPT_CACHE:
            entry = (await fetch_sources([script_path])).get(script_path, {})
            if entry.get("error"):
                raise RuntimeError(entry["error"])
        old_source = SCRIPT_CACHE.get(script_path, "")
        new_source = apply_text_edits(old_source, edits or [])
    else:
        old_source = SCRIPT_CACHE.get(script_path)
    data = await send_command("edit_script", {"path": script_path, "source": new_source, "mode": mode,
                                              "prune": prune}, timeout=30.0)
    invalidate_cache(script_path, data.get("path"), data.get("ref"))
    SCRIPT_CACHE[script_path] = new_source
    saved = dump_file_path(EDITED_DIR, safe_script_filename(data.get("path") or script_path))
    saved.write_text(new_source, encoding="utf-8")
    data["saved_to"] = str(saved)
    if old_source is not None:
        data["diff"] = short_diff(old_source, new_source, data.get("path") or script_path)
    return to_json(data)


@mcp.tool()
async def revert_script(script_path: str) -> str:
    """Discards live edits of a script: stops the edited copy, re-enables the original, restores a hot-reloaded
    module table and drops the stored source."""
    data = await send_command("revert_script", {"path": script_path}, timeout=20.0)
    invalidate_cache(script_path, data.get("path"), data.get("ref"))
    return to_json(data)


@mcp.tool()
async def get_properties(instance_path: str, property_names: list[str] | None = None) -> str:
    """Properties window: reads properties, attributes and tags of an instance. Without property_names a broad
    common set is read (plus everything getproperties reports if the executor has it). Hidden properties can be
    requested by name (gethiddenproperty is used when available)."""
    payload: dict[str, Any] = {"path": instance_path}
    if property_names is not None:
        payload["names"] = property_names
    return to_json(await send_command("get_properties", payload, timeout=15.0))


@mcp.tool()
async def set_properties(instance_path: str, properties: dict[str, Any] | None = None,
                         attributes: dict[str, Any] | None = None, add_tags: list[str] | None = None,
                         remove_tags: list[str] | None = None) -> str:
    """Changes properties/attributes/tags of an instance (undoable). Typed values use {"$type": ..., "value": ...}
    as described in the server module header, e.g. {"Size": {"$type": "Vector3", "value": [4, 1, 2]},
    "Material": "Neon", "Parent": {"$type": "Instance", "value": "game.Workspace"}}. To remove an attribute use
    {"$type": "nil"}. Per-property failures are reported in `errors` without stopping the rest."""
    payload: dict[str, Any] = {"path": instance_path}
    for key, value in (("properties", properties), ("attributes", attributes), ("add_tags", add_tags),
                       ("remove_tags", remove_tags)):
        if value is not None:
            payload[key] = value
    return to_json(await send_command("set_properties", payload, timeout=15.0))


@mcp.tool()
async def create_instance(class_name: str, parent_path: str, name: str | None = None,
                          properties: dict[str, Any] | None = None, attributes: dict[str, Any] | None = None,
                          source: str | None = None, mode: str = "auto") -> str:
    """Insert Object: creates an instance under parent_path (undoable). For script classes `source` sets the code;
    it is handled like edit_script with the given mode (a new LocalScript under PlayerScripts/PlayerGui runs)."""
    payload: dict[str, Any] = {"class_name": class_name, "parent": parent_path, "mode": mode}
    for key, value in (("name", name), ("properties", properties), ("attributes", attributes), ("source", source)):
        if value is not None:
            payload[key] = value
    return to_json(await send_command("create_instance", payload, timeout=20.0))


@mcp.tool()
async def delete_instance(instance_path: str, permanent: bool = False) -> str:
    """Deletes an instance. By default it is parented to nil so undo_last_change can bring it back;
    permanent=true calls Destroy() instead (not undoable). Services cannot be deleted."""
    data = await send_command("delete_instance", {"path": instance_path, "destroy": permanent}, timeout=15.0)
    invalidate_cache(instance_path, data.get("path"))
    return to_json(data)


@mcp.tool()
async def clone_instance(instance_path: str, parent_path: str | None = None, new_name: str | None = None) -> str:
    """Duplicate (Ctrl+D): clones an instance into parent_path (default: the same parent). Undoable."""
    payload: dict[str, Any] = {"path": instance_path}
    if parent_path is not None:
        payload["parent"] = parent_path
    if new_name is not None:
        payload["name"] = new_name
    return to_json(await send_command("clone_instance", payload, timeout=15.0))


@mcp.tool()
async def move_instance(instance_path: str, new_parent_path: str, new_name: str | None = None) -> str:
    """Reparents (drag in Explorer) and optionally renames an instance. Undoable."""
    properties: dict[str, Any] = {"Parent": {"$type": "Instance", "value": new_parent_path}}
    if new_name is not None:
        properties["Name"] = new_name
    data = await send_command("set_properties", {"path": instance_path, "properties": properties}, timeout=15.0)
    SCRIPT_CACHE.clear()
    return to_json(data)


@mcp.tool()
async def undo_last_change(steps: int = 1) -> str:
    """Ctrl+Z for changes made through these tools (properties, create, clone, delete, script edits/reverts)."""
    data = await send_command("undo", {"steps": steps}, timeout=20.0)
    SCRIPT_CACHE.clear()
    return to_json(data)


@mcp.tool()
async def get_change_history() -> str:
    """Lists the undo history (newest first) and every script that currently has a live edit."""
    return to_json(await send_command("get_history", {}, timeout=10.0))


@mcp.tool()
async def get_output_log(limit: int = 200, contains: str = "", message_types: list[str] | None = None) -> str:
    """Output window: recent LogService messages (prints, warnings, errors with stack info), oldest first.
    message_types filters by MessageOutput, MessageInfo, MessageWarning, MessageError."""
    payload: dict[str, Any] = {"limit": limit, "contains": contains}
    if message_types:
        payload["types"] = message_types
    return to_json(await send_command("get_output", payload, timeout=10.0))


@mcp.tool()
async def place_file_list_scripts(place_file: str, query: str = "", limit: int = 5000) -> str:
    """Lists scripts inside a saved .rbxlx/.rbxmx file (e.g. one written by save_full_place). Relative names are
    looked up in roblox_dumps/places first."""
    return to_json(await asyncio.to_thread(rbxlx.list_scripts, resolve_place_file(place_file), query, limit))


@mcp.tool()
async def place_file_read_script(place_file: str, script_path: str, start_line: int = 1, end_line: int = 0) -> str:
    """Reads one script's Source from a saved .rbxlx/.rbxmx file, with line numbers."""
    found = await asyncio.to_thread(rbxlx.read_scripts, resolve_place_file(place_file), [script_path])
    entry = next(iter(found.values()))
    numbered, total, first, last = number_lines(entry.get("source", ""), start_line, end_line)
    meta = {"path": entry["path"], "class": entry["class"], "total_lines": total, "shown": f"{first}-{last}"}
    return json.dumps(meta, ensure_ascii=False) + "\n" + numbered


@mcp.tool()
async def place_file_write_scripts(place_file: str, sources: dict[str, str] | None = None,
                                   edits: dict[str, list[dict[str, Any]]] | None = None,
                                   output_file: str | None = None) -> str:
    """Edits scripts in a saved .rbxlx and writes the result to a NEW file (default <name>_edited.rbxlx next to
    the original), ready to open in Studio. `sources` maps script path -> full new source; `edits` maps script
    path -> list of edits in the same format as edit_script."""
    place = resolve_place_file(place_file)
    replacements = dict(sources or {})
    if edits:
        current = await asyncio.to_thread(rbxlx.read_scripts, place, list(edits))
        for path, script_edits in edits.items():
            key = path if path.startswith("game.") else "game." + path
            replacements[path] = apply_text_edits(replacements.get(path, current[key].get("source", "")), script_edits)
    result = await asyncio.to_thread(rbxlx.write_scripts, place, replacements, output_file)
    return to_json(result)


def resolve_place_file(name: str) -> Path:
    candidate = Path(name).expanduser()
    if not candidate.is_absolute() and not candidate.exists() and (PLACE_DIR / candidate).exists():
        candidate = PLACE_DIR / candidate
    return candidate


async def main() -> None:
    ws_server = await websockets.serve(ws_handler, "127.0.0.1", BRIDGE_PORT, max_size=100 * 1024 * 1024)
    async with ws_server:
        await mcp.run_stdio_async()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Roblox executor MCP WebSocket bridge")
    parser.add_argument("--port", type=parse_bridge_port, default=BRIDGE_PORT, help="WebSocket port (default: 8765)")
    BRIDGE_PORT = parser.parse_args().port
    asyncio.run(main())
