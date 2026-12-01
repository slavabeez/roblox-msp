# Built by Olivia — https://discord.gg/ojailbreaks
"""Submit one authenticated command to the running local PC bridge controller."""

import argparse
import json
import re
import time
import uuid
from pathlib import Path


def request(tool: str, arguments: dict, timeout: float) -> dict:
    runtime = Path(__file__).resolve().parent / ".bridge-runtime"
    control = json.loads((runtime / "control.json").read_text(encoding="utf-8"))
    token = control.get("token", "")
    if control.get("status") != "ready" or not re.fullmatch(r"[0-9a-f]{64}", token):
        raise RuntimeError("PC bridge controller is not ready")
    if tool not in control.get("tools", []):
        raise ValueError("Tool is not supported by this controller")
    job_id = uuid.uuid4().hex
    payload = json.dumps({"token": token, "tool": tool, "arguments": arguments}, ensure_ascii=False).encode("utf-8")
    if len(payload) > 1024 * 1024:
        raise ValueError("Request exceeds 1 MiB")
    pending = runtime / "requests" / f"{job_id}.tmp"
    destination = pending.with_suffix(".json")
    with pending.open("xb") as output:
        output.write(payload)
    pending.replace(destination)
    response = runtime / "responses" / f"{job_id}.json"
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if response.is_file():
            return json.loads(response.read_text(encoding="utf-8"))
        time.sleep(0.25)
    raise TimeoutError(f"No response before deadline; job {job_id} may still be running")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tool")
    parser.add_argument("--arguments", type=Path, help="UTF-8 JSON object; defaults to an empty object")
    parser.add_argument("--timeout", type=float, default=330)
    parameters = parser.parse_args()
    if not 0 < parameters.timeout <= 600:
        parser.error("timeout must be greater than zero and at most 600 seconds")
    arguments = json.loads(parameters.arguments.read_text(encoding="utf-8")) if parameters.arguments else {}
    if not isinstance(arguments, dict):
        parser.error("arguments must be a JSON object")
    result = request(parameters.tool, arguments, parameters.timeout)
    print(json.dumps(result, ensure_ascii=False, indent=2))
    raise SystemExit(1 if result.get("isError") else 0)
