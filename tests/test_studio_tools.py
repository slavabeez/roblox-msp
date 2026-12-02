"""Offline checks for the Studio-style MCP tools; the Roblox bridge is replaced by a fake send_command."""

import asyncio
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("mcp_server", ROOT / "mcp server.py")
server = importlib.util.module_from_spec(spec)
spec.loader.exec_module(server)

import place_file  # noqa: E402  (imported after the server put ROOT on sys.path)

PLACE = """<roblox version="4">
<Item class="Workspace" referent="RBX1"><Properties><string name="Name">Workspace</string></Properties>
  <Item class="Folder" referent="RBX2"><Properties><string name="Name">Lib</string></Properties>
    <Item class="ModuleScript" referent="RBX3"><Properties><string name="Name">Config</string>
      <ProtectedString name="Source"><![CDATA[return {
	speed = 1,
}
]]></ProtectedString></Properties></Item>
    <Item class="Script" referent="RBX4"><Properties><string name="Name">Main</string>
      <ProtectedString name="Source">print("a &lt; b")</ProtectedString></Properties></Item>
  </Item>
</Item>
</roblox>
"""


class FakeBridge:
    def __init__(self, sources):
        self.sources = dict(sources)
        self.calls = []

    async def __call__(self, action, payload=None, timeout=30.0):
        payload = payload or {}
        self.calls.append((action, payload))
        if action == "read_scripts":
            return {"scripts": [{"path": path, "ref": "@ref:1", "class": "ModuleScript", "origin": "decompile",
                                 "source": self.sources[path]} if path in self.sources
                                else {"path": path, "error": "Instance path not found: " + path}
                                for path in payload["paths"]]}
        if action == "list_scripts":
            return {"count": len(self.sources), "truncated": False,
                    "scripts": [{"path": path, "ref": f"@ref:{i}"} for i, path in enumerate(self.sources)]}
        if action == "edit_script":
            self.sources[payload["path"]] = payload["source"]
            return {"applied": "hot_reload", "path": payload["path"], "ref": "@ref:1"}
        raise AssertionError(f"unexpected action {action}")


class TextEditTests(unittest.TestCase):
    def test_exact_replacement_must_be_unique(self):
        self.assertEqual(server.apply_text_edits("a = 1\nb = 1\n", [{"old_text": "b = 1", "new_text": "b = 2"}]),
                         "a = 1\nb = 2\n")
        with self.assertRaisesRegex(ValueError, "matches 2 places"):
            server.apply_text_edits("x x", [{"old_text": "x", "new_text": "y"}])
        self.assertEqual(server.apply_text_edits("x x", [{"old_text": "x", "new_text": "y", "replace_all": True}]), "y y")
        with self.assertRaisesRegex(ValueError, "not found"):
            server.apply_text_edits("abc", [{"old_text": "zzz", "new_text": ""}])

    def test_line_range_replace_insert_and_delete(self):
        source = "one\ntwo\nthree\n"
        self.assertEqual(server.apply_text_edits(source, [{"start_line": 2, "end_line": 2, "new_text": "TWO"}]),
                         "one\nTWO\nthree\n")
        self.assertEqual(server.apply_text_edits(source, [{"start_line": 2, "end_line": 1, "new_text": "ins"}]),
                         "one\nins\ntwo\nthree\n")
        self.assertEqual(server.apply_text_edits(source, [{"start_line": 1, "end_line": 2, "new_text": ""}]), "three\n")
        with self.assertRaisesRegex(ValueError, "outside"):
            server.apply_text_edits(source, [{"start_line": 9, "new_text": ""}])

    def test_number_lines_window(self):
        text, total, first, last = server.number_lines("a\nb\nc", 2, 0)
        self.assertEqual((text, total, first, last), ("2| b\n3| c", 3, 2, 3))


class ToolTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.original = server.send_command
        server.SCRIPT_CACHE.clear()

    def tearDown(self):
        server.send_command = self.original
        server.SCRIPT_CACHE.clear()

    async def test_tools_are_registered(self):
        names = {tool.name for tool in await server.mcp.list_tools()}
        for expected in ("list_scripts", "read_script", "grep_scripts", "edit_script", "revert_script",
                         "get_properties", "set_properties", "create_instance", "delete_instance",
                         "clone_instance", "move_instance", "undo_last_change", "get_change_history",
                         "get_output_log", "place_file_list_scripts", "place_file_read_script",
                         "place_file_write_scripts", "execute_luau", "decompile_script"):
            self.assertIn(expected, names)

    async def test_read_edit_and_grep_use_live_source(self):
        bridge = FakeBridge({"game.ReplicatedStorage.Config": "return {\n\tspeed = 1,\n}\n"})
        server.send_command = bridge
        text = await server.read_script("game.ReplicatedStorage.Config", save_to_disk=False)
        meta, body = text.split("\n", 1)
        self.assertEqual(json.loads(meta)["total_lines"], 3)
        self.assertIn("2| \tspeed = 1,", body)
        result = json.loads(await server.edit_script("game.ReplicatedStorage.Config",
                                                     edits=[{"old_text": "speed = 1", "new_text": "speed = 9"}]))
        self.assertEqual(bridge.calls[-1][1]["source"], "return {\n\tspeed = 9,\n}\n")
        self.assertIn("+\tspeed = 9,", result["diff"])
        self.assertTrue(Path(result["saved_to"]).is_file())
        found = json.loads(await server.grep_scripts("SPEED = 9"))
        self.assertEqual(found["match_count"], 1)
        self.assertEqual(found["matches"][0]["line"], 2)
        reads = [call for call in bridge.calls if call[0] == "read_scripts"]
        self.assertEqual(len(reads), 1, "edited source should be served from the cache")

    async def test_edit_requires_exactly_one_source_form(self):
        with self.assertRaises(ValueError):
            await server.edit_script("game.X")
        with self.assertRaises(ValueError):
            await server.edit_script("game.X", new_source="", edits=[])

    async def test_read_error_is_raised(self):
        server.send_command = FakeBridge({})
        with self.assertRaisesRegex(RuntimeError, "not found"):
            await server.read_script("game.Missing", save_to_disk=False)


class PlaceFileTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.place = Path(self.temporary.name) / "fixture.rbxlx"
        self.place.write_text(PLACE, encoding="utf-8")

    def tearDown(self):
        self.temporary.cleanup()

    def test_list_read_and_write_new_place(self):
        listed = place_file.list_scripts(self.place)
        self.assertEqual([entry["path"] for entry in listed["scripts"]],
                         ["game.Workspace.Lib.Config", "game.Workspace.Lib.Main"])
        found = place_file.read_scripts(self.place, ["Workspace.Lib.Main"])
        self.assertEqual(found["game.Workspace.Lib.Main"]["source"], 'print("a < b")')
        result = place_file.write_scripts(self.place, {"game.Workspace.Lib.Main": 'print("edited & <ok>")'})
        output = Path(result["output"])
        self.assertEqual(output.name, "fixture_edited.rbxlx")
        self.assertEqual(self.place.read_text(encoding="utf-8"), PLACE, "original must stay untouched")
        edited = place_file.read_scripts(output, ["game.Workspace.Lib.Main", "game.Workspace.Lib.Config"])
        self.assertEqual(edited["game.Workspace.Lib.Main"]["source"], 'print("edited & <ok>")')
        self.assertEqual(edited["game.Workspace.Lib.Config"]["source"], "return {\n\tspeed = 1,\n}\n")

    def test_tool_applies_edits_to_place_file(self):
        result = json.loads(asyncio.run(server.place_file_write_scripts(
            str(self.place), edits={"game.Workspace.Lib.Config": [{"old_text": "speed = 1", "new_text": "speed = 3"}]})))
        edited = place_file.read_scripts(result["output"], ["game.Workspace.Lib.Config"])
        self.assertIn("speed = 3", edited["game.Workspace.Lib.Config"]["source"])

    def test_missing_path_and_binary_file_are_rejected(self):
        with self.assertRaisesRegex(ValueError, "not found"):
            place_file.read_scripts(self.place, ["game.Workspace.Nope"])
        binary = Path(self.temporary.name) / "binary.rbxl"
        binary.write_bytes(b"<roblox!\x89\xff")
        with self.assertRaisesRegex(ValueError, "Binary"):
            place_file.list_scripts(binary)


if __name__ == "__main__":
    unittest.main()
