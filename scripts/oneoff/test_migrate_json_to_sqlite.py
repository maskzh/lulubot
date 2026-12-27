#!/usr/bin/env python3
"""migrate_json_to_sqlite.py 的隔离单测（仅用 Python 标准库）。"""
import json, os, sqlite3, stat, subprocess, sys, tempfile, unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "migrate_json_to_sqlite.py")


def write_json(path, value):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(value, f, ensure_ascii=False)


def run_script(home, *args):
    return subprocess.run([sys.executable, SCRIPT, "--home", home, *args], capture_output=True, text=True)


class MigrateScriptTest(unittest.TestCase):
    def make_home(self, tmp):
        home = os.path.join(tmp, "home")
        os.makedirs(os.path.join(home, "state"), exist_ok=True)
        write_json(os.path.join(home, "state", "schema.json"), {"version": 2})
        return home

    def test_cleanup_only_removes_exact_managed_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = self.make_home(tmp)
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

            proc = run_script(home, "--cleanup")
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
                write_json(os.path.join(home, "state", "bots.json"), [{
                    "id": "b", "name": "B", "agentId": "pi", "workspacePath": os.path.join(home, "bots", "b"), "createdAt": base,
                }])
                write_json(os.path.join(home, "state", "threads.json"), [{
                    "id": "b", "botId": "b", "title": "B", "kind": "default", "status": "open",
                    "runDir": os.path.join(home, "bots", "b"), "launchMode": "hosted", "agentId": "pi",
                    "createdAt": base, "updatedAt": base, "lastActiveAt": base,
                }])
                write_json(os.path.join(home, "state", filename), rows)
                proc = run_script(home, "--cleanup")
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
            ws = os.path.join(home, "bots", "b")
            write_json(os.path.join(home, "state", "bots.json"), [{
                "id": "b", "name": "B", "agentId": "pi", "workspacePath": ws, "createdAt": base,
            }])
            write_json(os.path.join(home, "state", "threads.json"), [{
                "id": "b", "botId": "b", "title": "B", "kind": "default", "status": "open", "runDir": ws,
                "launchMode": "hosted", "agentId": "pi", "createdAt": base, "updatedAt": base, "lastActiveAt": base,
            }])
            os.makedirs(ws, exist_ok=True)
            hist = os.path.join(ws, "history.jsonl")
            with open(hist, "w", encoding="utf-8") as f:
                f.write("{bad json\n")
                f.write(json.dumps({"id": "t-hist", "botId": "b", "prompt": "ok", "createdAt": base, "status": "completed"}) + "\n")
            strict = run_script(home, "--strict", "--cleanup")
            self.assertNotEqual(strict.returncode, 0)
            self.assertFalse(os.path.exists(os.path.join(home, "state", "lulubot.db")))
            self.assertTrue(os.path.exists(hist))
            with open(os.path.join(home, "state", "schema.json"), encoding="utf-8") as f:
                self.assertEqual(json.load(f), {"version": 2})

            proc = run_script(home, "--cleanup")
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            self.assertIn("archived_tasks", proc.stdout)
            line = next(l for l in proc.stdout.splitlines() if l.startswith("archived_tasks"))
            cols = line.split()
            self.assertEqual(cols[1:], ["2", "1", "1"], line)
            self.assertTrue(os.path.exists(hist), "含坏行的 history.jsonl 不应被 cleanup 删除")
            with open(os.path.join(home, "state", "schema.json"), encoding="utf-8") as f:
                self.assertEqual(json.load(f), {"version": 3, "storage": "sqlite"})

    def test_verify_bin_failure_blocks_switch_and_cleanup(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = self.make_home(tmp)
            write_json(os.path.join(home, "state", "agent-sessions.json"), {})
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

    def test_project_board_rebuilds_log_derived_fields_from_empty(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = self.make_home(tmp)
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
            proc = run_script(home)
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
