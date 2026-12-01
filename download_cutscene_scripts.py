# Built by Olivia — https://discord.gg/ojailbreaks
"""Recover only the cutscene instances catalogued in the current Roblox session."""

import argparse
import hashlib
import json
import re
import time
from pathlib import Path

from bridge_request import request


def unpack(reply: dict) -> dict:
    if reply.get("isError"):
        raise RuntimeError(json.dumps(reply, ensure_ascii=False))
    text = next(item["text"] for item in reply["result"]["content"] if item["type"] == "text")
    return json.loads(json.loads(text)["output"])


def save_manifest(path: Path, data: dict) -> None:
    temporary = path.with_suffix(".tmp")
    temporary.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
    temporary.replace(path)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--batch-size", type=int, default=4)
    parser.add_argument("--max-scripts", type=int)
    args = parser.parse_args()
    if not 1 <= args.batch_size <= 8:
        parser.error("batch-size must be from 1 to 8")
    root = Path("roblox_dumps/cutscenes")
    catalogue = json.loads((root / "live_manifest.json").read_text(encoding="utf-8"))
    records_path = root / "download_manifest.json"
    if records_path.exists():
        data = json.loads(records_path.read_text(encoding="utf-8"))
        if data["run_id"] != catalogue["run_id"]:
            raise RuntimeError("Saved manifest belongs to another live catalogue")
    else:
        data = {"run_id": catalogue["run_id"], "scripts": {}, "complete": False}
    records = data["scripts"]
    source_root = root / "sources"
    source_root.mkdir(parents=True, exist_ok=True)
    pending = [item for item in catalogue["scripts"] if item["id"] not in records]
    if args.max_scripts is not None:
        pending = pending[:args.max_scripts]
    started = time.monotonic()
    while pending:
        selected = pending[:args.batch_size]
        ids = "{" + ",".join(json.dumps(item["id"]) for item in selected) + "}"
        code = '''local bridge=getgenv().__McpPcBridgeV2
local catalogue=bridge and bridge.CutsceneExport
assert(catalogue and catalogue.run_id==RUN_ID,"Live script catalogue has changed")
assert(type(decompile)=="function","Executor missing decompile")
local results={}
local started=os.clock()
for _,id in ipairs(IDS) do
    local object=catalogue.items[id]
    local ok,source=pcall(function()
        assert(object,"Script instance not found")
        return decompile(object)
    end)
    local item={id=id,ok=ok}
    if ok and type(source)=="string" and #source>0 then
        item.source=source
        local compiled,reason=loadstring(source,"RecoveredCutscene_"..id)
        item.compiles=compiled~=nil
        if not compiled then item.compile_error=tostring(reason) end
    else
        item.ok=false
        item.error=tostring(source)
    end
    table.insert(results,item)
    task.wait()
    if os.clock()-started>18 then break end
end
return game:GetService("HttpService"):JSONEncode({results=results})'''
        code = code.replace("RUN_ID", json.dumps(catalogue["run_id"])).replace("IDS", ids)
        result = unpack(request("execute_luau", {"code": code}, 45))
        by_id = {item["id"]: item for item in selected}
        if not result.get("results"):
            raise RuntimeError("Decompiler returned no results")
        completed_ids = set()
        for result_item in result["results"]:
            item_id = result_item["id"]
            if item_id not in by_id:
                raise RuntimeError("Unexpected script ID in response")
            completed_ids.add(item_id)
            record = dict(by_id[item_id])
            record["ok"] = bool(result_item["ok"])
            if result_item["ok"]:
                source = result_item["source"]
                if "decompiling is disabled" in source[:500].lower():
                    record.update(ok=False, error="Decompiler returned an export placeholder")
                else:
                    safe_name = re.sub(r"[^A-Za-z0-9_.-]", "_", record["name"])[:100] or "script"
                    source_file = source_root / f"{int(item_id):05d}_{safe_name}.luau"
                    raw = source.encode("utf-8")
                    source_file.write_bytes(raw)
                    record.update(source_file=str(source_file.resolve()), size_bytes=len(raw),
                                  sha256=hashlib.sha256(raw).hexdigest(), compiles=result_item.get("compiles", False))
                    if result_item.get("compile_error"):
                        record["compile_error"] = result_item["compile_error"]
            else:
                record["error"] = result_item.get("error", "Unknown decompiler error")
            records[item_id] = record
        pending = [item for item in pending if item["id"] not in completed_ids]
        data["complete"] = len(records) == len(catalogue["scripts"])
        save_manifest(records_path, data)
        print(json.dumps({"processed": len(records), "total": len(catalogue["scripts"]),
                          "saved": sum(bool(item.get("source_file")) for item in records.values()),
                          "compile_errors": sum(bool(item.get("source_file")) and not item.get("compiles") for item in records.values()),
                          "elapsed_seconds": round(time.monotonic()-started, 1)}), flush=True)


if __name__ == "__main__":
    main()
