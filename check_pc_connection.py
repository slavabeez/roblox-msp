# Built by Olivia — https://discord.gg/ojailbreaks
"""Check the actual MCP -> WebSocket -> Roblox round trip without executing game code."""

import argparse
import asyncio
import hmac
import json
import os
import re
import secrets
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client


TOOLS = frozenset({
    "get_place_info", "get_place_tree", "search_instances", "execute_luau",
    "decompile_script", "find_and_dump_animations", "save_full_place",
    "list_scripts", "read_script", "grep_scripts", "edit_script", "revert_script",
    "get_properties", "set_properties", "create_instance", "delete_instance", "clone_instance",
    "move_instance", "undo_last_change", "get_change_history", "get_output_log",
    "place_file_list_scripts", "place_file_read_script", "place_file_write_scripts",
})
JOB_ID = re.compile(r"[0-9a-f]{32}\Z")
MAX_JOB_BYTES = 1024 * 1024


def atomic_json(path: Path, data: dict) -> None:
    temporary = path.with_name(f".{path.name}.{secrets.token_hex(8)}.tmp")
    try:
        with temporary.open("x", encoding="utf-8") as output:
            json.dump(data, output, ensure_ascii=False, indent=2)
        temporary.replace(path)
    finally:
        temporary.unlink(missing_ok=True)


class LocalControlQueue:
    """One JSON job per <lowercase hex32>.json; other filenames are ignored.

    A job contains {token, tool, arguments}. Responses retain the complete MCP
    result in `result`; only tool/isError are printed. Claimed files stay outside
    requests while a call runs, so a cancelled controller cannot replay them.
    """

    def __init__(self, root: Path, port: int, poll_seconds: float = 0.2):
        self.root = root.absolute()
        self.port = port
        self.poll_seconds = poll_seconds
        self.token = secrets.token_hex(32)
        self.session_id = secrets.token_hex(16)
        self.requests = self.root / "requests"
        self.responses = self.root / "responses"
        self.processing = self.root / "processing" / self.session_id
        for directory in (self.root, self.requests, self.responses,
                          self.processing.parent, self.processing):
            if directory.resolve() != directory:
                raise ValueError("Control directory is redirected")
            directory.mkdir(parents=True, exist_ok=True)
        self.control_path = self.root / "control.json"
        self.publish("starting", initial=True)

    def active(self) -> bool:
        try:
            current = json.loads(self.control_path.read_text(encoding="utf-8"))
            return current.get("token") == self.token
        except (OSError, ValueError, AttributeError):
            return False

    def publish(self, status: str, *, initial: bool = False) -> None:
        if not initial and not self.active():
            return
        atomic_json(self.control_path, {
            "status": status, "token": self.token, "session_id": self.session_id,
            "pid": os.getpid(), "address": f"ws://127.0.0.1:{self.port}",
            "requests": str(self.requests), "responses": str(self.responses),
            "tools": sorted(TOOLS), "max_request_bytes": MAX_JOB_BYTES,
        })

    async def process_one(self, session: ClientSession) -> bool:
        """Claim at most one request atomically, execute it, and write a reply."""
        if not self.active():
            return False
        for candidate in self.requests.iterdir():
            if candidate.suffix != ".json" or not JOB_ID.fullmatch(candidate.stem):
                continue
            job_id = candidate.stem
            if not candidate.is_file() or candidate.is_symlink() or candidate.resolve() != candidate:
                continue
            claimed = self.processing / candidate.name
            if claimed.exists():
                continue
            try:
                candidate.rename(claimed)
            except (FileNotFoundError, FileExistsError):
                continue
            response_path = self.responses / candidate.name
            # IDs are single-use; a resubmission must not repeat an exec/export.
            if response_path.exists():
                claimed.unlink(missing_ok=True)
                return True
            tool = None
            try:
                with claimed.open("rb") as source:
                    raw = source.read(MAX_JOB_BYTES + 1)
                if len(raw) > MAX_JOB_BYTES:
                    raise ValueError("Request exceeds 1 MiB")
                job = json.loads(raw.decode("utf-8"))
                if not isinstance(job, dict):
                    raise ValueError("Request must be a JSON object")
                token = job.get("token")
                if (not isinstance(token, str) or not re.fullmatch(r"[0-9a-f]{64}", token)
                        or not hmac.compare_digest(token, self.token)):
                    raise ValueError("Invalid or stale session token")
                requested_tool = job.get("tool")
                if not isinstance(requested_tool, str) or requested_tool not in TOOLS:
                    raise ValueError("Tool is not allowed")
                tool = requested_tool
                arguments = job.get("arguments", {})
                if not isinstance(arguments, dict):
                    raise ValueError("arguments must be a JSON object")
                timeout = timedelta(seconds=330 if tool == "save_full_place" else 90)
                result = await session.call_tool(tool, arguments, read_timeout_seconds=timeout)
                reply = {"id": job_id, "tool": tool, "isError": bool(result.isError),
                         "result": result.model_dump(mode="json", by_alias=True)}
            except Exception as error:
                reply = {"id": job_id, "tool": tool, "isError": True,
                         "error": str(error), "result": None}
            atomic_json(response_path, reply)
            claimed.unlink(missing_ok=True)
            print(json.dumps({"tool": tool, "isError": reply["isError"]}), flush=True)
            return True
        return False

    async def serve(self, session: ClientSession) -> None:
        self.publish("ready")
        try:
            while self.active():
                if not await self.process_one(session):
                    await asyncio.sleep(self.poll_seconds)
        finally:
            self.publish("stopped")


async def check(port: int, wait_seconds: int, keep_alive: bool) -> None:
    base = Path(__file__).resolve().parent
    report_path = base / ".bridge-runtime" / "connection.json"
    report_path.parent.mkdir(parents=True, exist_ok=True)
    queue = LocalControlQueue(report_path.parent, port) if keep_alive else None

    def report(status: str, **details: object) -> None:
        data = {"status": status, "address": f"ws://127.0.0.1:{port}",
                "checked_at": datetime.now(timezone.utc).isoformat(), **details}
        temporary = report_path.with_suffix(".tmp")
        temporary.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
        temporary.replace(report_path)
        print(json.dumps(data, ensure_ascii=False), flush=True)
        if queue is not None:
            queue.publish(status)

    parameters = StdioServerParameters(
        command=sys.executable,
        args=[str(base / "mcp server.py"), "--port", str(port)],
        cwd=str(base),
    )
    report("starting")
    async with stdio_client(parameters) as (read, write):
        async with ClientSession(read, write) as session:
            await session.initialize()
            report("waiting_for_roblox")
            deadline = asyncio.get_running_loop().time() + wait_seconds
            last_error = "Roblox client has not connected"
            while asyncio.get_running_loop().time() < deadline:
                result = await session.call_tool("get_place_info", {})
                if not result.isError:
                    text = next((item.text for item in result.content if item.type == "text"), "")
                    data = json.loads(text)
                    if not isinstance(data, dict) or "place_id" not in data:
                        raise RuntimeError("get_place_info returned an unexpected response")
                    report("connected", place_id=data["place_id"], bridge=data.get("bridge"),
                           round_trip="MCP -> WebSocket -> Roblox -> WebSocket -> MCP")
                    if keep_alive:
                        await queue.serve(session)
                    return
                last_error = next((item.text for item in result.content if item.type == "text"), "Unknown bridge error")
                await asyncio.sleep(1)
            report("timeout", error=last_error)
            raise TimeoutError("Roblox did not complete the connection check before the deadline")


def positive_integer(raw: str) -> int:
    value = int(raw)
    if value < 1:
        raise argparse.ArgumentTypeError("value must be positive")
    return value


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=positive_integer, default=8876)
    parser.add_argument("--wait", type=positive_integer, default=180)
    parser.add_argument("--keep-alive", action="store_true")
    arguments = parser.parse_args()
    if arguments.port > 65535:
        parser.error("port must be from 1 to 65535")
    asyncio.run(check(arguments.port, arguments.wait, arguments.keep_alive))
