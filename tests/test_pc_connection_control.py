# Built by Olivia — https://discord.gg/ojailbreaks
"""Local control queue checks; no subprocess, socket or live MCP session is used."""

import asyncio
import contextlib
import io
import json
import tempfile
import unittest
from datetime import timedelta
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock
from uuid import uuid4

from mcp.types import CallToolResult, TextContent

from check_pc_connection import LocalControlQueue, MAX_JOB_BYTES


class ControlQueueTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        scratch = Path(__file__).resolve().parents[1] / ".bridge-runtime"
        self.temporary = tempfile.TemporaryDirectory(prefix="control-test-", dir=scratch)
        self.queue = LocalControlQueue(Path(self.temporary.name) / "runtime", 8876)
        self.result = CallToolResult(
            content=[TextContent(type="text", text="private source/dump content")], isError=False)
        self.session = SimpleNamespace(call_tool=AsyncMock(return_value=self.result))
        self.output = io.StringIO()
        self.stdout = contextlib.redirect_stdout(self.output)
        self.stdout.__enter__()

    def tearDown(self):
        self.stdout.__exit__(None, None, None)
        self.temporary.cleanup()

    def submit(self, *, job_id=None, tool="get_place_info", arguments=None, token=None):
        job_id = job_id or uuid4().hex
        data = {"token": self.queue.token if token is None else token,
                "tool": tool, "arguments": {} if arguments is None else arguments}
        (self.queue.requests / f"{job_id}.json").write_text(json.dumps(data), encoding="utf-8")
        return job_id

    def response(self, job_id):
        return json.loads((self.queue.responses / f"{job_id}.json").read_text(encoding="utf-8"))

    async def test_result_is_complete_but_stdout_contains_only_tool_and_is_error(self):
        job_id = self.submit(tool="save_full_place", arguments={"file_prefix": "current"})
        self.assertTrue(await self.queue.process_one(self.session))
        self.session.call_tool.assert_awaited_once_with(
            "save_full_place", {"file_prefix": "current"}, read_timeout_seconds=timedelta(seconds=330))
        reply = self.response(job_id)
        self.assertFalse(reply["isError"])
        self.assertEqual(reply["result"]["content"][0]["text"], "private source/dump content")
        self.assertEqual(json.loads(self.output.getvalue()), {"tool": "save_full_place", "isError": False})
        self.assertFalse((self.queue.requests / f"{job_id}.json").exists())
        self.assertFalse(list(self.queue.responses.glob("*.tmp")))
        self.assertFalse(list(self.queue.processing.iterdir()))

    async def test_tool_error_result_is_preserved(self):
        self.session.call_tool.return_value = CallToolResult(
            content=[TextContent(type="text", text="Roblox is offline")], isError=True)
        job_id = self.submit()
        await self.queue.process_one(self.session)
        self.assertTrue(self.response(job_id)["isError"])
        self.assertEqual(self.response(job_id)["result"]["content"][0]["text"], "Roblox is offline")

    async def test_malformed_job_does_not_poison_next_job(self):
        malformed = uuid4().hex
        (self.queue.requests / f"{malformed}.json").write_text("{broken", encoding="utf-8")
        await self.queue.process_one(self.session)
        self.assertTrue(self.response(malformed)["isError"])
        self.session.call_tool.assert_not_awaited()
        valid = self.submit()
        await self.queue.process_one(self.session)
        self.assertFalse(self.response(valid)["isError"])
        self.session.call_tool.assert_awaited_once()

    async def test_non_object_and_non_object_arguments_are_rejected(self):
        job_id = uuid4().hex
        (self.queue.requests / f"{job_id}.json").write_text("[]", encoding="utf-8")
        await self.queue.process_one(self.session)
        self.assertIn("JSON object", self.response(job_id)["error"])
        job_id = self.submit(arguments=[])
        await self.queue.process_one(self.session)
        self.assertIn("arguments must", self.response(job_id)["error"])
        self.session.call_tool.assert_not_awaited()

    async def test_missing_wrong_and_non_string_token_are_rejected(self):
        for token in ("", "a" * 64, 42, "ю" * 64):
            with self.subTest(token=token):
                job_id = self.submit(token=token)
                await self.queue.process_one(self.session)
                self.assertTrue(self.response(job_id)["isError"])
                self.assertIn("session token", self.response(job_id)["error"])
        self.session.call_tool.assert_not_awaited()

    async def test_tool_whitelist_blocks_unknown_and_wrong_type_names(self):
        for tool in ("not_a_tool", "__class__", ["get_place_info"]):
            with self.subTest(tool=tool):
                job_id = self.submit(tool=tool)
                await self.queue.process_one(self.session)
                self.assertIn("not allowed", self.response(job_id)["error"])
        self.session.call_tool.assert_not_awaited()

    async def test_oversized_request_is_rejected_before_json_or_tool_call(self):
        job_id = uuid4().hex
        (self.queue.requests / f"{job_id}.json").write_bytes(b"x" * (MAX_JOB_BYTES + 1))
        await self.queue.process_one(self.session)
        self.assertIn("exceeds 1 MiB", self.response(job_id)["error"])
        self.session.call_tool.assert_not_awaited()

    async def test_only_strict_lowercase_hex32_json_regular_files_are_processed(self):
        for name in ("invalid.json", "A" * 32 + ".json", uuid4().hex + ".txt"):
            (self.queue.requests / name).write_text("{}", encoding="utf-8")
        (self.queue.requests / (uuid4().hex + ".json")).mkdir()
        self.assertFalse(await self.queue.process_one(self.session))
        self.session.call_tool.assert_not_awaited()
        self.assertFalse(list(self.queue.responses.iterdir()))

    async def test_requests_are_claimed_before_call_and_processed_one_at_a_time(self):
        first = self.submit(arguments={"marker": "first"})
        second = self.submit(arguments={"marker": "second"})
        processed = []

        async def inspect_claim(name, arguments, **kwargs):
            current = first if arguments["marker"] == "first" else second
            processed.append(current)
            self.assertFalse((self.queue.requests / f"{current}.json").exists())
            self.assertTrue((self.queue.processing / f"{current}.json").exists())
            self.assertFalse((self.queue.responses / f"{current}.json").exists())
            await asyncio.sleep(0)
            return self.result

        self.session.call_tool.side_effect = inspect_claim
        self.assertTrue(await self.queue.process_one(self.session))
        self.session.call_tool.assert_awaited_once()
        waiting = second if processed[0] == first else first
        self.assertTrue((self.queue.requests / f"{waiting}.json").exists())
        self.session.call_tool.side_effect = None
        self.assertTrue(await self.queue.process_one(self.session))
        self.assertFalse(self.response(first)["isError"])
        self.assertFalse(self.response(second)["isError"])

    async def test_call_exception_is_reported_and_following_job_still_runs(self):
        self.session.call_tool.side_effect = RuntimeError("MCP session disconnected")
        first = self.submit()
        await self.queue.process_one(self.session)
        self.assertIn("session disconnected", self.response(first)["error"])
        self.session.call_tool.side_effect = None
        second = self.submit()
        await self.queue.process_one(self.session)
        self.assertFalse(self.response(second)["isError"])

    async def test_completed_id_cannot_repeat_tool_side_effects(self):
        job_id = self.submit()
        await self.queue.process_one(self.session)
        self.submit(job_id=job_id)
        await self.queue.process_one(self.session)
        self.session.call_tool.assert_awaited_once()
        self.assertFalse(self.response(job_id)["isError"])

    async def test_token_rotation_rejects_old_jobs_and_does_not_get_overwritten(self):
        job_id = self.submit()
        replacement = LocalControlQueue(self.queue.root, 8876)
        self.assertNotEqual(replacement.token, self.queue.token)
        self.assertFalse(await self.queue.process_one(self.session))
        self.queue.publish("stopped")
        control = json.loads(self.queue.control_path.read_text(encoding="utf-8"))
        self.assertEqual(control["token"], replacement.token)
        await replacement.process_one(self.session)
        self.assertIn("stale session token", self.response(job_id)["error"])
        self.session.call_tool.assert_not_awaited()

    async def test_cancellation_keeps_claim_outside_request_queue(self):
        entered = asyncio.Event()

        async def long_call(*args, **kwargs):
            entered.set()
            await asyncio.Event().wait()

        self.session.call_tool.side_effect = long_call
        job_id = self.submit()
        pending = asyncio.create_task(self.queue.process_one(self.session))
        await entered.wait()
        pending.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await pending
        self.assertFalse((self.queue.requests / f"{job_id}.json").exists())
        self.assertTrue((self.queue.processing / f"{job_id}.json").exists())
        self.assertFalse((self.queue.responses / f"{job_id}.json").exists())


if __name__ == "__main__":
    unittest.main()
