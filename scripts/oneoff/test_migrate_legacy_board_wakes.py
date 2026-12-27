#!/usr/bin/env python3
"""migrate_legacy_board_wakes.py 的隔离单测（仅用 Python 标准库）。"""
import fcntl
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "migrate_legacy_board_wakes.py")

BASE_DDL = """
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE bots (id TEXT PRIMARY KEY, is_lead INTEGER NOT NULL DEFAULT 0, created_ms INTEGER NOT NULL, ord INTEGER NOT NULL, body TEXT NOT NULL);
CREATE TABLE threads (id TEXT PRIMARY KEY, bot_id TEXT NOT NULL REFERENCES bots(id) ON DELETE CASCADE, project_id TEXT, kind TEXT NOT NULL, status TEXT NOT NULL, ord INTEGER NOT NULL, body TEXT NOT NULL);
CREATE TABLE tasks (
  id TEXT PRIMARY KEY, seq INTEGER NOT NULL UNIQUE, thread_id TEXT NOT NULL, bot_id TEXT NOT NULL, status TEXT NOT NULL,
  parent_task_id TEXT, root_task_id TEXT, created_ms INTEGER NOT NULL, archived INTEGER NOT NULL DEFAULT 0, body TEXT NOT NULL
);
CREATE TABLE board_state (board_key TEXT PRIMARY KEY, last_seq INTEGER NOT NULL DEFAULT 0, body TEXT NOT NULL);
CREATE TABLE board_events (
  board_key TEXT NOT NULL REFERENCES board_state(board_key) ON DELETE CASCADE, seq INTEGER NOT NULL, kind TEXT NOT NULL,
  task_id TEXT, parent_task_id TEXT, from_thread_id TEXT, target_thread_id TEXT, turn_id TEXT, dedup_key TEXT, line TEXT NOT NULL,
  PRIMARY KEY (board_key, seq)
) WITHOUT ROWID;
"""

V3_DDL = """
ALTER TABLE tasks ADD COLUMN retry_epoch INTEGER NOT NULL DEFAULT 0;
ALTER TABLE tasks ADD COLUMN attempt_generation INTEGER NOT NULL DEFAULT 0;
CREATE TABLE board_deliveries (
  board_key TEXT NOT NULL, event_seq INTEGER NOT NULL, target_thread_id TEXT NOT NULL REFERENCES threads(id) ON DELETE CASCADE,
  wake_task_id TEXT, state TEXT NOT NULL, created_ms INTEGER NOT NULL, updated_ms INTEGER NOT NULL,
  PRIMARY KEY (board_key, event_seq, target_thread_id)
) WITHOUT ROWID;
"""


def setup_db(home, version=3):
    state = os.path.join(home, "state")
    os.makedirs(state, exist_ok=True)
    db_path = os.path.join(state, "lulubot.db")
    conn = sqlite3.connect(db_path)
    conn.executescript(BASE_DDL)
    if version >= 3:
        conn.executescript(V3_DDL)
    conn.execute(f"PRAGMA user_version={version}")
    conn.execute("INSERT INTO meta(key,value) VALUES('next_task_seq','5'),('commit_seq','10')")
    for bot_id, name in (("b-owner", "Owner"), ("b-req", "Requester")):
        conn.execute(
            "INSERT INTO bots(id,is_lead,created_ms,ord,body) VALUES(?,?,?,?,?)",
            (bot_id, 0, 1, 0, json.dumps({"id": bot_id, "name": name})),
        )
    for tid, bot, status in (("t-open", "b-owner", "open"), ("t-closed", "b-owner", "closed")):
        conn.execute(
            "INSERT INTO threads(id,bot_id,kind,status,ord,body) VALUES(?,?,?,?,?,?)",
            (tid, bot, "default", status, 0, json.dumps({"id": tid, "botId": bot})),
        )
    conn.commit()
    return conn, db_path


def put_board(conn, board_key, flags, entries=()):
    body = {"rootTaskId": board_key, "lastSeq": len(entries), "readSeqByThread": {}}
    if flags is not None:
        body["pending" + "WakeByThread"] = {tid: True for tid in flags.get("by", {})}
        body["pending" + "WakeRequesterByThread"] = flags.get("req", {})
        body["pending" + "WakeTaskIdByThread"] = flags.get("task", {})
    conn.execute("INSERT INTO board_state(board_key,last_seq,body) VALUES(?,?,?)",
                 (board_key, len(entries), json.dumps(body)))
    for seq, entry in entries:
        line = json.dumps({"seq": seq, **entry})
        conn.execute(
            "INSERT INTO board_events(board_key,seq,kind,task_id,parent_task_id,from_thread_id,target_thread_id,turn_id,dedup_key,line) "
            "VALUES(?,?,?,?,?,?,?,?,?,?)",
            (board_key, seq, entry["kind"], entry.get("taskId"), entry.get("parentTaskId"), entry.get("fromThreadId"),
             entry.get("targetThreadId"), entry.get("turnId"), entry.get("dedupKey", ""), line),
        )
    conn.commit()


class MigrateLegacyWakeScriptTest(unittest.TestCase):
    def run_script(self, home, *args):
        return subprocess.run([sys.executable, SCRIPT, "--home", home, *args], capture_output=True, text=True)

    def test_dry_run_execute_and_idempotent(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = os.path.join(tmp, "home")
            conn, db_path = setup_db(home)
            put_board(conn, "prj-demo", {"by": {"t-open": True}, "req": {"t-open": "b-req"}, "task": {"t-open": ""}},
                      entries=[
                          (1, {"kind": "reply", "taskId": "h1", "fromBotId": "b-req", "targetBotId": "b-owner", "fromName": "Requester", "text": "旧进展一", "dedupKey": "e1"}),
                          (2, {"kind": "reply", "taskId": "h2", "fromBotId": "b-req", "targetBotId": "b-owner", "fromName": "Requester", "text": "旧进展二", "dedupKey": "e2"}),
                      ])
            conn.close()

            dry = self.run_script(home, "--dry-run")
            self.assertEqual(dry.returncode, 0, dry.stderr)
            self.assertIn("dry-run 完成", dry.stdout)
            conn = sqlite3.connect(db_path)
            body = json.loads(conn.execute("SELECT body FROM board_state WHERE board_key='prj-demo'").fetchone()[0])
            self.assertIn("pending" + "WakeByThread", body)
            self.assertEqual(conn.execute("SELECT COUNT(*) FROM tasks").fetchone()[0], 0)
            self.assertEqual(conn.execute("SELECT value FROM meta WHERE key='next_task_seq'").fetchone()[0], "5")
            conn.close()

            first = self.run_script(home)
            self.assertEqual(first.returncode, 0, first.stderr)
            self.assertIn("tasks=1", first.stdout)
            self.assertIn("deliveries=2", first.stdout)
            conn = sqlite3.connect(db_path)
            body = json.loads(conn.execute("SELECT body FROM board_state WHERE board_key='prj-demo'").fetchone()[0])
            self.assertNotIn("pending" + "WakeByThread", body)
            self.assertNotIn("pending" + "WakeRequesterByThread", body)
            self.assertNotIn("pending" + "WakeTaskIdByThread", body)
            task = conn.execute("SELECT id,seq,thread_id,bot_id,status,root_task_id,body FROM tasks").fetchone()
            self.assertEqual(task[1], 6)
            self.assertEqual(task[2], "t-open")
            self.assertEqual(task[3], "b-owner")
            self.assertEqual(task[4], "queued")
            self.assertIsNone(task[5])  # 项目看板任务不写 rootTaskId
            task_body = json.loads(task[6])
            self.assertEqual(task_body["status"], "queued")
            self.assertEqual(task_body["fromBotId"], "b-req")
            self.assertEqual(task_body["fromThreadId"], "b-req")
            self.assertIn("2 条新进展", task_body["prompt"])
            rows = conn.execute("SELECT event_seq,wake_task_id,state FROM board_deliveries ORDER BY event_seq").fetchall()
            self.assertEqual([(r[0], r[1], r[2]) for r in rows], [(1, task[0], "enqueued"), (2, task[0], "enqueued")])
            self.assertEqual(conn.execute("SELECT value FROM meta WHERE key='commit_seq'").fetchone()[0], "11")
            conn.close()

            second = self.run_script(home)
            self.assertEqual(second.returncode, 0, second.stderr)
            self.assertIn("flags=0", second.stdout)
            conn = sqlite3.connect(db_path)
            self.assertEqual(conn.execute("SELECT COUNT(*) FROM tasks").fetchone()[0], 1)
            self.assertEqual(conn.execute("SELECT COUNT(*) FROM board_deliveries").fetchone()[0], 2)
            self.assertEqual(conn.execute("SELECT value FROM meta WHERE key='commit_seq'").fetchone()[0], "11")
            conn.close()

    def test_task_id_branch_and_anomalies_dropped(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = os.path.join(tmp, "home")
            conn, db_path = setup_db(home)
            # 已有 queued 任务 + 无对应 wake 事件：补写 wake 事件与 enqueued 台账
            conn.execute(
                "INSERT INTO tasks(id,seq,thread_id,bot_id,status,created_ms,body) VALUES(?,?,?,?,?,?,?)",
                ("task-keep", 1, "t-open", "b-owner", "queued", 1, json.dumps({"id": "task-keep", "threadId": "t-open", "status": "queued"})),
            )
            conn.execute(
                "INSERT INTO tasks(id,seq,thread_id,bot_id,status,created_ms,body) VALUES(?,?,?,?,?,?,?)",
                ("task-done", 2, "t-open", "b-owner", "completed", 1, json.dumps({"id": "task-done", "threadId": "t-open", "status": "completed"})),
            )
            conn.commit()
            put_board(conn, "legacy-tree", {
                "by": {"t-open": True, "t-closed": True, "t-missing": True},
                "req": {"t-open": "b-req", "t-closed": "b-req", "t-missing": "b-req"},
                "task": {"t-open": "task-keep", "t-closed": "task-done", "t-missing": ""},
            })
            conn.close()
            res = self.run_script(home)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("tasks=0", res.stdout)
            self.assertIn("dropped=2", res.stdout)
            conn = sqlite3.connect(db_path)
            rows = conn.execute("SELECT event_seq,wake_task_id,state FROM board_deliveries").fetchall()
            self.assertEqual(rows, [(1, "task-keep", "enqueued")])
            ev = conn.execute("SELECT seq,kind,task_id,dedup_key FROM board_events WHERE board_key='legacy-tree'").fetchone()
            self.assertEqual(ev, (1, "wake", "task-keep", "migrate-wake:task-keep"))
            body = json.loads(conn.execute("SELECT body FROM board_state WHERE board_key='legacy-tree'").fetchone()[0])
            self.assertEqual(body["lastSeq"], 1)
            self.assertNotIn("pending" + "WakeByThread", body)
            conn.close()


    def test_v2_database_pre_upgrade_execution(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = os.path.join(tmp, "home")
            conn, db_path = setup_db(home, version=2)
            put_board(conn, "prj-v2", {"by": {"t-open": True}, "req": {"t-open": "b-req"}, "task": {"t-open": ""}},
                      entries=[
                          (1, {"kind": "reply", "taskId": "h1", "fromBotId": "b-req", "targetBotId": "b-owner",
                               "fromName": "Requester", "text": "升级前旧进展", "dedupKey": "v2e1"}),
                      ])
            conn.close()

            res = self.run_script(home)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("tasks=1", res.stdout)
            self.assertIn("v2_deferred=1", res.stdout)
            conn = sqlite3.connect(db_path)
            self.assertEqual(conn.execute("PRAGMA user_version").fetchone()[0], 2)
            cols = [r[1] for r in conn.execute("PRAGMA table_info(tasks)")]
            self.assertNotIn("retry_epoch", cols)
            self.assertNotIn("attempt_generation", cols)
            tables = {r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")}
            self.assertNotIn("board_deliveries", tables)
            task = conn.execute("SELECT id,seq,thread_id,bot_id,status,body FROM tasks").fetchone()
            self.assertEqual(task[1], 6)
            self.assertEqual(task[2], "t-open")
            self.assertEqual(task[3], "b-owner")
            self.assertEqual(task[4], "queued")
            task_body = json.loads(task[5])
            self.assertEqual(task_body["prompt"], "升级前旧进展")
            body = json.loads(conn.execute("SELECT body FROM board_state WHERE board_key='prj-v2'").fetchone()[0])
            self.assertNotIn("pending" + "WakeByThread", body)
            self.assertEqual(conn.execute("SELECT value FROM meta WHERE key='commit_seq'").fetchone()[0], "11")
            conn.close()

            again = self.run_script(home)
            self.assertEqual(again.returncode, 0, again.stderr)
            self.assertIn("flags=0", again.stdout)

    def test_rejects_when_server_instance_lock_held(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = os.path.join(tmp, "home")
            conn, db_path = setup_db(home)
            put_board(conn, "prj-locked", {"by": {"t-open": True}, "req": {"t-open": ""}, "task": {"t-open": ""}},
                      entries=[(1, {"kind": "reply", "taskId": "h1", "fromBotId": "b-req", "targetBotId": "b-owner",
                                    "fromName": "Requester", "text": "持锁时的旧进展", "dedupKey": "l1"})])
            conn.close()
            run_dir = os.path.join(home, "run")
            os.makedirs(run_dir, exist_ok=True)
            lock_path = os.path.join(run_dir, "server.sock.lock")
            fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o644)
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            try:
                res = self.run_script(home)
            finally:
                fcntl.flock(fd, fcntl.LOCK_UN)
                os.close(fd)
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("server 正在运行", res.stderr)
            conn = sqlite3.connect(db_path)
            body = json.loads(conn.execute("SELECT body FROM board_state WHERE board_key='prj-locked'").fetchone()[0])
            self.assertIn("pending" + "WakeByThread", body)
            self.assertEqual(conn.execute("SELECT COUNT(*) FROM tasks").fetchone()[0], 0)
            self.assertEqual(conn.execute("SELECT COUNT(*) FROM board_deliveries").fetchone()[0], 0)
            conn.close()


if __name__ == "__main__":
    unittest.main()
