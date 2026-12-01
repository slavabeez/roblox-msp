import argparse
import asyncio
import base64
import json
import re
from pathlib import Path
from typing import Any

import websockets
from mcp.server.fastmcp import FastMCP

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
            raise RuntimeError(result["error"])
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
    """Выполняет произвольный Luau-код в контексте инжектора и возвращает результат."""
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


async def main() -> None:
    ws_server = await websockets.serve(ws_handler, "127.0.0.1", BRIDGE_PORT, max_size=100 * 1024 * 1024)
    async with ws_server:
        await mcp.run_stdio_async()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Roblox executor MCP WebSocket bridge")
    parser.add_argument("--port", type=parse_bridge_port, default=BRIDGE_PORT, help="WebSocket port (default: 8765)")
    BRIDGE_PORT = parser.parse_args().port
    asyncio.run(main())
