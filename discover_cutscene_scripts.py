import json
from collections import Counter
from pathlib import Path
from bridge_request import request

code = '''local bridge=getgenv().__McpPcBridgeV2
assert(bridge and not bridge.stopped,"Bridge is not running")
local roots={game:GetService("ReplicatedStorage"),game:GetService("ReplicatedFirst"),game:GetService("StarterPlayer"),game:GetService("StarterGui")}
local player=game:GetService("Players").LocalPlayer
if player then
    for _, name in ipairs({"PlayerScripts","PlayerGui"}) do
        local root=player:FindFirstChild(name)
        if root then table.insert(roots,root) end
    end
end
local catalogue={run_id=game:GetService("HttpService"):GenerateGUID(false),items={},manifest={}}
local seen={}
local scanned=0
for _,root in ipairs(roots) do
    for _,object in ipairs(root:GetDescendants()) do
        scanned=scanned+1
        assert(scanned<=200000,"Discovery limit exceeded")
        if scanned%300==0 then task.wait() end
        if object:IsA("LuaSourceContainer") and not seen[object] then
            local path=object:GetFullName()
            local lower=path:lower()
            if lower:find("cutscene",1,true) or lower:find("cinematic",1,true)
                or lower:find("replicatedstorage.client.modules.moonlite",1,true)==1 then
                seen[object]=true
                local id=tostring(#catalogue.manifest+1)
                catalogue.items[id]=object
                table.insert(catalogue.manifest,{id=id,path="game."..path,class=object.ClassName,name=object.Name})
            end
        end
    end
end
bridge.CutsceneExport=catalogue
return game:GetService("HttpService"):JSONEncode({run_id=catalogue.run_id,scanned=scanned,scripts=catalogue.manifest})'''

reply = request("execute_luau", {"code": code}, 45)
if reply.get("isError"):
    raise RuntimeError(json.dumps(reply, ensure_ascii=False))
result = reply["result"]
outer = json.loads(next(item["text"] for item in result["content"] if item["type"] == "text"))
data = json.loads(outer["output"])
counts = Counter(item["path"] for item in data["scripts"])
for item in data["scripts"]:
    item["ambiguous_path"] = counts[item["path"]] > 1
output = Path("roblox_dumps/cutscenes/live_manifest.json")
output.parent.mkdir(parents=True, exist_ok=True)
output.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
print(json.dumps({"manifest": str(output.resolve()), "count": len(data["scripts"]),
                  "ambiguous_scripts": sum(item["ambiguous_path"] for item in data["scripts"]),
                  "scanned": data["scanned"]}, ensure_ascii=False, indent=2))
