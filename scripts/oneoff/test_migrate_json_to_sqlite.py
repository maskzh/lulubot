#!/usr/bin/env python3
"""migrate_json_to_sqlite.py 的隔离单测（仅用 Python 标准库）。"""
import json, os, sqlite3, subprocess, sys, tempfile, unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "migrate_json_to_sqlite.py")
FAKE_VERIFY = r'''#!/usr/bin/env python3
import json, sqlite3, sys
args = sys.argv[1:]
if len(args) != 3 or args[0] != "store-check" or args[1] != "--db":
    sys.exit(2)
db = sqlite3.connect("file:" + args[2] + "?mode=ro", uri=True)
try:
    version = db.execute("PRAGMA user_version").fetchone()[0]
    if version <= 0:
        sys.exit(1)
    tables = {r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    for name in ("meta", "bots", "projects", "threads", "tasks", "surfaces", "schedules", "read_cursors", "board_state", "board_events"):
        if name not in tables:
            sys.exit(1)
    for (body,) in db.execute("SELECT body FROM bots"):
        obj = json.loads(body)
        if "name" in obj and not isinstance(obj["name"], str):
            sys.exit(1)
    for table in ("projects", "threads", "tasks", "surfaces", "schedules", "board_state"):
        for (body,) in db.execute(f"SELECT body FROM {table}"):
            json.loads(body)
    for (line,) in db.execute("SELECT line FROM board_events"):
        json.loads(line)
finally:
    db.close()
print("fake-store-check ok")
'''


def write_json(path, value):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(value, f, ensure_ascii=False)


def make_verify(tmp):
    path = os.path.join(tmp, "fake_verify.py")
    with open(path, "w", encoding="utf-8") as f:
        f.write(FAKE_VERIFY)
    os.chmod(path, 0o755)
    return path


def run_script(home, *args):
    return subprocess.run([sys.executable, SCRIPT, "--home", home, *args], capture_output=True, text=True)


def basic_state(home, *, bot=None, thread=None, tasks=None, surfaces=None, schedules=None, histories=None):
    base = "2026-12-20T10:00:00Z"
    ws = os.path.join(home, "bots", "b")
    write_json(os.path.join(home, "state", "bots.json"), [bot or {
        "id": "b", "name": "B", "agentId": "pi", "workspacePath": ws, "createdAt": base,
    }])
    write_json(os.path.join(home, "state", "threads.json"), [thread or {
        "id": "b", "botId": "b", "title": "B", "kind": "default", "status": "open", "runDir": ws,
        "launchMode": "hosted", "agentId": "pi", "createdAt": base, "updatedAt": base, "lastActiveAt": base,
    }])
    write_json(os.path.join(home, "state", "tasks.json"), tasks if tasks is not None else [{
        "id": "t-active", "botId": "b", "botName": "B", "prompt": "hi", "threadId": "b",
        "createdAt": base, "status": "completed",
    }])
    write_json(os.path.join(home, "state", "surfaces.json"), surfaces if surfaces is not None else [])
    write_json(os.path.join(home, "state", "schedules.json"), schedules if schedules is not None else [])
    write_json(os.path.join(home, "state", "read-cursors.json"), {"b": 1766224800.0})
    write_json(os.path.join(home, "state", "agent-sessions.json"), {})
    for rel, content in (histories or {}).items():
        path = os.path.join(home, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            f.write(content)


class MigrateScriptTest(unittest.TestCase):
    def make_home(self, tmp):
        home = os.path.join(tmp, "home")
        os.makedirs(os.path.join(home, "state"), exist_ok=True)
        write_json(os.path.join(home, "state", "schema.json"), {"version": 2})
        return home

    def test_cleanup_only_removes_exact_managed_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = self.make_home(tmp)
            verify = make_verify(tmp)
            base = "2026-12-20T10:00:00Z"
            bot_ws = os.path.join(home, "bots", "b")
            write_json(os.path.join(home, "state", "bots.json"), [{
                "id": "b", "name": "B", "agentId": "pi", "workspacePath": bot_ws, "createdAt": base,
            }])
            write_json(os.path.join(home, "state", "projects.json"), [{
                "id": "prj-a", "name": "A", "leadBotId": "b", "memberBotIds": ["b"], "createdAt": base,
            }])
            write_json(os.path.join(home, "state", "threads.json"), [{
                "id": "b", "botId": "b", "title": "B", "kind": "default", "status": "open", "runDir": bot_ws,
                "launchMode": "hosted", "agentId": "pi", "createdAt": base, "updatedAt": base, "lastActiveAt": base,
            }])
            write_json(os.path.join(home, "state", "tasks.json"), [{
                "id": "t-active", "botId": "b", "botName": "B", "prompt": "hi", "threadId": "b",
                "createdAt": base, "status": "completed",
            }])
            write_json(os.path.join(home, "state", "surfaces.json"), [])
            write_json(os.path.join(home, "state", "schedules.json"), [])
            write_json(os.path.join(home, "state", "read-cursors.json"), {"b": 1766224800.0})
            write_json(os.path.join(home, "state", "agent-sessions.json"), {})
            managed_hist = os.path.join(bot_ws, "history.jsonl")
            os.makedirs(bot_ws, exist_ok=True)
            with open(managed_hist, "w", encoding="utf-8") as f:
                f.write(json.dumps({
                    "id": "t-old", "botId": "b", "botName": "B", "prompt": "old",
                    "createdAt": base, "status": "completed",
                }) + "\n")
            managed_board = os.path.join(home, "projects", "prj-a", "board-state.json")
            write_json(managed_board, {"rootTaskId": "prj-a", "lastSeq": 0, "wakeCount": 0, "readSeqByThread": {}})
            workspace_hist = os.path.join(bot_ws, "work", "history.jsonl")
            workspace_board = os.path.join(home, "projects", "prj-a", "files", "board-state.json")
            os.makedirs(os.path.dirname(workspace_hist), exist_ok=True)
            os.makedirs(os.path.dirname(workspace_board), exist_ok=True)
            with open(workspace_hist, "w", encoding="utf-8") as f: f.write("WORKSPACE-HISTORY\n")
            with open(workspace_board, "w", encoding="utf-8") as f: f.write("WORKSPACE-BOARD\n")
            board_log = os.path.join(home, "projects", "prj-a", "board.jsonl")
            with open(board_log, "w", encoding="utf-8") as f: f.write("")

            proc = run_script(home, "--cleanup", "--verify-bin", verify)
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            self.assertTrue(os.path.exists(os.path.join(home, "state", "lulubot.db")))
            self.assertFalse(os.path.exists(managed_hist))
            self.assertFalse(os.path.exists(managed_board))
            for name in ("bots.json", "projects.json", "threads.json", "tasks.json", "surfaces.json",
                         "schedules.json", "read-cursors.json", "agent-sessions.json"):
                self.assertFalse(os.path.exists(os.path.join(home, "state", name)), name)
            self.assertTrue(os.path.exists(board_log), "board.jsonl 派生副本不能清理")
            with open(workspace_hist, encoding="utf-8") as f: self.assertEqual(f.read(), "WORKSPACE-HISTORY\n")
            with open(workspace_board, encoding="utf-8") as f: self.assertEqual(f.read(), "WORKSPACE-BOARD\n")
            with open(os.path.join(home, "state", "schema.json"), encoding="utf-8") as f:
                self.assertEqual(json.load(f), {"version": 3, "storage": "sqlite"})

    def test_cleanup_whitelist_rejects_nested_run_dir_and_zero_byte_json(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = self.make_home(tmp)
            verify = make_verify(tmp)
            base = "2026-12-20T10:00:00Z"
            ws = os.path.join(home, "bots", "b")
            nested = os.path.join(ws, "work")
            basic_state(home, thread={
                "id": "b", "botId": "b", "title": "B", "kind": "default", "status": "open", "runDir": nested,
                "launchMode": "hosted", "agentId": "pi", "createdAt": base, "updatedAt": base, "lastActiveAt": base,
            })
            write_json(os.path.join(home, "state", "tasks.json"), [])
            os.remove(os.path.join(home, "state", "tasks.json"))
            open(os.path.join(home, "state", "tasks.json"), "wb").close()  # 零字节损坏 JSON
            os.makedirs(nested, exist_ok=True)
            with open(os.path.join(nested, "history.jsonl"), "w", encoding="utf-8") as f:
                f.write(json.dumps({"id": "t-nested", "botId": "b", "prompt": "nested", "createdAt": base, "status": "completed"}) + "\n")

            strict = run_script(home, "--strict", "--cleanup", "--verify-bin", verify)
            self.assertNotEqual(strict.returncode, 0)
            self.assertFalse(os.path.exists(os.path.join(home, "state", "lulubot.db")))
            self.assertTrue(os.path.exists(os.path.join(home, "state", "tasks.json")))

            proc = run_script(home, "--cleanup", "--verify-bin", verify)
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            self.assertIn("empty_json_file", proc.stderr)
            self.assertTrue(os.path.exists(os.path.join(home, "state", "tasks.json")), "零字节 JSON 禁止进入清理清单")
            nested_hist = os.path.join(nested, "history.jsonl")
            self.assertTrue(os.path.exists(nested_hist), "runDir 子目录 history.jsonl 禁止进入清理清单")
            with open(nested_hist, encoding="utf-8") as f:
                self.assertIn("t-nested", f.read())

    def test_bad_timestamp_and_bad_schedule_block_before_rename(self):
        cases = [
            ("task_completed_at", "tasks.json", [{
                "id": "t1", "botId": "b", "prompt": "x", "createdAt": "2026-12-20T10:00:00Z",
                "completedAt": "not-a-time", "status": "completed",
            }]),
            ("schedule_last_fired_at", "schedules.json", [{
                "id": "s1", "botId": "b", "name": "s", "kind": {"type": "cron", "expression": "0 9 * * *"},
                "createdAt": "2026-12-20T10:00:00Z", "lastFiredAt": "bad",
            }]),
        ]
        base = "2026-12-20T10:00:00Z"
        for label, filename, rows in cases:
            with self.subTest(label=label), tempfile.TemporaryDirectory() as tmp:
                home = self.make_home(tmp)
                verify = make_verify(tmp)
                basic_state(home)
                write_json(os.path.join(home, "state", filename), rows)
                proc = run_script(home, "--cleanup", "--verify-bin", verify)
                self.assertNotEqual(proc.returncode, 0)
                self.assertFalse(os.path.exists(os.path.join(home, "state", "lulubot.db")))
                self.assertFalse(os.path.exists(os.path.join(home, "state", "lulubot.db.tmp")))
                with open(os.path.join(home, "state", "schema.json"), encoding="utf-8") as f:
                    self.assertEqual(json.load(f), {"version": 2})
                self.assertTrue(os.path.exists(os.path.join(home, "state", filename)))

    def test_strict_blocks_bad_history_line_and_source_counts_raw_lines(self):
        base = "2026-12-20T10:00:00Z"
        with tempfile.TemporaryDirectory() as tmp:
            home = self.make_home(tmp)
            verify = make_verify(tmp)
            basic_state(home, histories={"bots/b/history.jsonl": "{bad json\n" + json.dumps({
                "id": "t-hist", "botId": "b", "prompt": "ok", "createdAt": base, "status": "completed",
            }) + "\n"})
            hist = os.path.join(home, "bots", "b", "history.jsonl")
            strict = run_script(home, "--strict", "--cleanup", "--verify-bin", verify)
            self.assertNotEqual(strict.returncode, 0)
            self.assertFalse(os.path.exists(os.path.join(home, "state", "lulubot.db")))
            self.assertTrue(os.path.exists(hist))
            with open(os.path.join(home, "state", "schema.json"), encoding="utf-8") as f:
                self.assertEqual(json.load(f), {"version": 2})

            proc = run_script(home, "--cleanup", "--verify-bin", verify)
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            self.assertIn("archived_tasks", proc.stdout)
            line = next(l for l in proc.stdout.splitlines() if l.startswith("archived_tasks"))
            cols = line.split()
            self.assertEqual(cols[1:], ["2", "1", "1"], line)
            self.assertTrue(os.path.exists(hist), "含坏行的 history.jsonl 不应被 cleanup 删除")
            with open(os.path.join(home, "state", "schema.json"), encoding="utf-8") as f:
                self.assertEqual(json.load(f), {"version": 3, "storage": "sqlite"})

    def test_unknown_disabled_tool_group_blocks_migration(self):
        with tempfile.TemporaryDirectory() as tmp:
            verify = make_verify(tmp)
            home = self.make_home(tmp + "-future_group")
            os.makedirs(home, exist_ok=True)
            write_json(os.path.join(home, "state", "schema.json"), {"version": 2})
            basic_state(home, bot={
                "id": "b", "name": "B", "agentId": "pi", "workspacePath": os.path.join(home, "bots", "b"),
                "createdAt": "2026-12-20T10:00:00Z", "disabledToolGroups": ["memory", "future_group"],
            })
            proc = run_script(home, "--cleanup", "--verify-bin", verify)
            self.assertNotEqual(proc.returncode, 0, "未知工具组应拒绝迁移")
            self.assertIn("未知工具组", proc.stderr + proc.stdout)
            self.assertFalse(os.path.exists(os.path.join(home, "state", "lulubot.db")))
            self.assertFalse(os.path.exists(os.path.join(home, "state", "lulubot.db.tmp")))
            with open(os.path.join(home, "state", "schema.json"), encoding="utf-8") as f:
                self.assertEqual(json.load(f), {"version": 2})
            self.assertTrue(os.path.exists(os.path.join(home, "state", "bots.json")))

    def test_known_and_legacy_v1_tool_groups_allowed(self):
        with tempfile.TemporaryDirectory() as tmp:
            verify = make_verify(tmp)
            for tag, groups in (
                ("new", ["memory", "artifactImage", "artifactVideo", "core"]),
                ("legacy", ["memory", "magpieImage", "magpieVideo", "artifacts"]),
            ):
                home = self.make_home(tmp + "-" + tag)
                os.makedirs(home, exist_ok=True)
                basic_state(home, bot={
                    "id": "b", "name": "B", "agentId": "pi", "workspacePath": os.path.join(home, "bots", "b"),
                    "createdAt": "2026-12-20T10:00:00Z",
                    "disabledToolGroups": groups,
                })
                proc = run_script(home, "--cleanup", "--verify-bin", verify)
                self.assertEqual(proc.returncode, 0, f"{tag} 应放行: {proc.stderr + proc.stdout}")
                self.assertTrue(os.path.exists(os.path.join(home, "state", "lulubot.db")))

    def test_verify_bin_required_and_bad_bot_name_blocked(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = self.make_home(tmp)
            verify = make_verify(tmp)
            basic_state(home, bot={
                "id": "b", "name": 123, "agentId": "pi",
                "workspacePath": os.path.join(home, "bots", "b"), "createdAt": "2026-12-20T10:00:00Z",
            })
            missing = run_script(home, "--cleanup")
            self.assertNotEqual(missing.returncode, 0, "缺少 --verify-bin 必须失败")
            self.assertFalse(os.path.exists(os.path.join(home, "state", "lulubot.db")))

            rejected = run_script(home, "--cleanup", "--verify-bin", verify)
            self.assertNotEqual(rejected.returncode, 0, "name=123 应被 verify-bin store-check 拦截")
            self.assertIn("Go 全表解码核验失败", rejected.stderr + rejected.stdout)
            self.assertFalse(os.path.exists(os.path.join(home, "state", "lulubot.db")))
            self.assertFalse(os.path.exists(os.path.join(home, "state", "lulubot.db.tmp")))
            self.assertTrue(os.path.exists(os.path.join(home, "state", "bots.json")), "验证失败不得 cleanup")
            with open(os.path.join(home, "state", "schema.json"), encoding="utf-8") as f:
                self.assertEqual(json.load(f), {"version": 2})

    def test_verify_bin_failure_blocks_switch_and_cleanup(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = self.make_home(tmp)
            basic_state(home)
            fake = os.path.join(tmp, "fake-verify.sh")
            with open(fake, "w", encoding="utf-8") as f:
                f.write("#!/bin/sh\necho 'mock go decode failed' >&2\nexit 1\n")
            os.chmod(fake, 0o755)
            proc = run_script(home, "--cleanup", "--verify-bin", fake)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("Go 全表解码核验失败", proc.stderr + proc.stdout)
            self.assertFalse(os.path.exists(os.path.join(home, "state", "lulubot.db")))
            self.assertFalse(os.path.exists(os.path.join(home, "state", "lulubot.db.tmp")))
            with open(os.path.join(home, "state", "schema.json"), encoding="utf-8") as f:
                self.assertEqual(json.load(f), {"version": 2})
            self.assertTrue(os.path.exists(os.path.join(home, "state", "agent-sessions.json")))

    def test_active_task_winner_reassigns_history_surface_to_active(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = self.make_home(tmp)
            verify = make_verify(tmp)
            base = "2026-12-20T10:00:00Z"
            surface = {
                "id": "sf-history", "botId": "b", "threadId": "b", "taskId": "t-shared",
                "status": "active", "mode": "interactive", "createdAt": base, "updatedAt": base,
            }
            hist_line = json.dumps({
                "task": {"id": "t-shared", "botId": "b", "botName": "B", "prompt": "old", "createdAt": base, "status": "completed"},
                "surfaces": [surface],
            }) + "\n"
            basic_state(home, tasks=[{
                "id": "t-shared", "botId": "b", "botName": "B", "prompt": "active", "threadId": "b",
                "createdAt": base, "status": "completed",
            }], surfaces=[], histories={"bots/b/history.jsonl": hist_line})
            proc = run_script(home, "--verify-bin", verify)
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            conn = sqlite3.connect(os.path.join(home, "state", "lulubot.db"))
            try:
                row = conn.execute("SELECT archived, archived_task_id, task_id FROM surfaces WHERE id='sf-history'").fetchone()
                task_rows = conn.execute("SELECT id, archived FROM tasks WHERE id='t-shared'").fetchall()
            finally:
                conn.close()
            self.assertEqual(row, (0, None, "t-shared"))
            self.assertEqual(task_rows, [("t-shared", 0)])

    def test_project_board_rebuilds_log_derived_fields_from_empty(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = self.make_home(tmp)
            verify = make_verify(tmp)
            board_dir = os.path.join(home, "projects", "prj-replay")
            os.makedirs(board_dir, exist_ok=True)
            write_json(os.path.join(board_dir, "board-state.json"), {
                "rootTaskId": "prj-replay", "coordinatorBotId": "b", "lastSeq": 2,
                "wakeCount": 1, "circuitBroken": True,
                "wakeCountByTurn": {"turn-1": 1},
                "circuitBrokenByTurn": {"turn-old": True},
                "readSeqByThread": {"thread-old": 9},
                "pendingWakeByThread": {"t1": True},
                "pendingWakeRequesterByThread": {"t1": "requester"},
                "pendingWakeTaskIdByThread": {"t1": "task-x"},
                "subagents": {"s1": {"subagentId": "s1", "ownerBotId": "b", "parentThreadId": "t1",
                                      "agentId": "a", "cwd": "/tmp", "awaitTurnAfter": 0}},
            })
            ts = "2026-12-20T10:00:00Z"
            lines = [
                {"seq": 1, "ts": ts, "kind": "wake", "turnId": "turn-1", "taskId": "tk1", "fromThreadId": "t1"},
                {"seq": 2, "ts": ts, "kind": "system", "dedupKey": "circuit-break:turn-1", "taskId": "tk2"},
                {"seq": 3, "ts": ts, "kind": "read", "fromThreadId": "t1", "readSeq": 3, "taskId": "tk3"},
            ]
            with open(os.path.join(board_dir, "board.jsonl"), "w", encoding="utf-8") as f:
                for line in lines:
                    f.write(json.dumps(line) + "\n")
            proc = run_script(home, "--verify-bin", verify)
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            conn = sqlite3.connect(os.path.join(home, "state", "lulubot.db"))
            try:
                body = json.loads(conn.execute("SELECT body FROM board_state WHERE board_key='prj-replay'").fetchone()[0])
                event_rows = conn.execute("SELECT seq, line FROM board_events WHERE board_key='prj-replay' ORDER BY seq").fetchall()
            finally:
                conn.close()
            self.assertEqual(body["wakeCountByTurn"], {"turn-1": 1})
            self.assertEqual(body["circuitBrokenByTurn"], {"turn-1": True})
            self.assertEqual(body["readSeqByThread"], {"t1": 3})
            self.assertEqual(body["coordinatorBotId"], "b")
            self.assertEqual(body["wakeCount"], 1)
            self.assertTrue(body["circuitBroken"])
            self.assertEqual(body["pendingWakeByThread"], {"t1": True})
            self.assertEqual(body["pendingWakeRequesterByThread"], {"t1": "requester"})
            self.assertEqual(body["pendingWakeTaskIdByThread"], {"t1": "task-x"})
            self.assertIn("s1", body["subagents"])
            self.assertEqual([r[0] for r in event_rows], [1, 2, 3])


if __name__ == "__main__":
    unittest.main()
