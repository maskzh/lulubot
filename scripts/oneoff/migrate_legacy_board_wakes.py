#!/usr/bin/env python3
"""一次性迁移旧版 board_state 挂起唤醒标记（PendingWake*）到 schema v3 的 queued 唤醒任务与 board_deliveries。

仅操作 SQLite <home>/state/lulubot.db；幂等，支持 --dry-run 只打印将执行的变更并回滚。
"""
import argparse
import datetime
import fcntl
import json
import os
import sqlite3
import sys
import uuid

LEGACY_WAKE_BY_THREAD = "pending" + "WakeByThread"
LEGACY_WAKE_REQUESTER_BY_THREAD = "pending" + "WakeRequesterByThread"
LEGACY_WAKE_TASK_ID_BY_THREAD = "pending" + "WakeTaskIdByThread"
PROJECT_ID_PREFIX = "prj-"
BOARD_USER_ACTOR_ID = "user"
MERGED_WAKE_PROMPT_FMT = "协作板有 %d 条新进展，请结合上方 <board> 记录继续处理。"
WAKE_PROMPT = "恢复旧版挂起的协作唤醒"


def now_wire(now):
    """返回协议线格式 UTC 毫秒时间戳（RFC3339，.000Z）。"""
    return now.strftime("%Y-%m-%dT%H:%M:%S.") + f"{now.microsecond // 1000:03d}Z"


def json_dumps(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def meta_int(conn, key):
    row = conn.execute("SELECT value FROM meta WHERE key=?", (key,)).fetchone()
    if not row or not str(row[0]).strip():
        return 0
    return int(str(row[0]).strip())


def meta_set(conn, key, value):
    conn.execute(
        "INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
        (key, str(value)),
    )


def next_meta_seq(conn, key):
    nxt = meta_int(conn, key) + 1
    meta_set(conn, key, nxt)
    return nxt


def load_json_body(raw):
    try:
        value = json.loads(raw or "{}")
    except (TypeError, ValueError):
        return {}
    return value if isinstance(value, dict) else {}


def is_project_board(board_key):
    return board_key.startswith(PROJECT_ID_PREFIX)


def table_exists(conn, name):
    return conn.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (name,)).fetchone() is not None


def new_task_id(now):
    return f"{now.astimezone().strftime('%Y%m%d-%H%M%S')}-{uuid.uuid4().hex[:6]}"


def append_wake_event(conn, board_key, state, task_id, owner_id, owner_name, thread_id, now, changed):
    seq = state["lastSeq"] + 1
    entry = {
        "seq": seq,
        "ts": now_wire(now),
        "kind": "wake",
        "taskId": task_id,
        "fromName": "",
        "targetBotId": owner_id,
        "targetName": owner_name,
        "targetThreadId": thread_id,
        "text": WAKE_PROMPT,
        "dedupKey": "migrate-wake:" + task_id,
    }
    line = json_dumps(entry)
    conn.execute(
        "INSERT INTO board_events(board_key, seq, kind, task_id, parent_task_id, from_thread_id, target_thread_id, turn_id, dedup_key, line) "
        "VALUES(?,?,?,?,?,?,?,?,?,?)",
        (board_key, seq, "wake", task_id, None, None, thread_id, None, entry["dedupKey"], line),
    )
    state["lastSeq"] = seq
    changed["events"] += 1
    return seq


def build_task_body(board_key, owner_id, owner_name, thread_id, sender_id, from_bot, parent_task_id, turn_id,
                    relay_depth, prompt, task_id, now):
    body = {
        "id": task_id,
        "botId": owner_id,
        "botName": owner_name,
        "prompt": prompt,
        "displayPrompt": prompt,
    }
    if from_bot:
        body["fromBotId"] = from_bot
        body["fromThreadId"] = from_bot
    if sender_id:
        body["senderBotId"] = sender_id
    if not is_project_board(board_key):
        body["rootTaskId"] = board_key
    if parent_task_id:
        body["parentTaskId"] = parent_task_id
    if relay_depth:
        body["relayDepth"] = relay_depth
    body["threadId"] = thread_id
    if turn_id:
        body["turnId"] = turn_id
    body["createdAt"] = now_wire(now)
    body["status"] = "queued"
    body["followUps"] = []
    body["postReplies"] = []
    body["isSystemEvent"] = False
    body["steps"] = []
    body["replyReminded"] = False
    return body


def insert_task(conn, board_key, owner_id, owner_name, thread_id, task_id, sender_id, from_bot, parent_task_id,
                turn_id, relay_depth, prompt, now, changed):
    seq = next_meta_seq(conn, "next_task_seq")
    body = build_task_body(board_key, owner_id, owner_name, thread_id, sender_id, from_bot, parent_task_id, turn_id,
                           relay_depth, prompt, task_id, now)
    conn.execute(
        "INSERT INTO tasks(id, seq, thread_id, bot_id, status, parent_task_id, root_task_id, created_ms, archived, body) "
        "VALUES(?,?,?,?,?,?,?,?,?,?)",
        (
            task_id,
            seq,
            thread_id,
            owner_id,
            "queued",
            parent_task_id or None,
            None if is_project_board(board_key) else board_key,
            int(now.timestamp() * 1000),
            0,
            json_dumps(body),
        ),
    )
    changed["tasks"] += 1


def insert_board_delivery(conn, board_key, event_seq, thread_id, wake_task_id, now_ms, changed, dry_run):
    if not changed.get("has_board_deliveries"):
        changed["deferred_v2"] += 1
        report(dry_run, f"board={board_key} thread={thread_id} event={event_seq} v2 库暂无 board_deliveries，启动新 server 后按 queued 唤醒任务自动 flush")
        return
    cur = conn.execute(
        "INSERT OR IGNORE INTO board_deliveries(board_key, event_seq, target_thread_id, wake_task_id, state, created_ms, updated_ms) "
        "VALUES(?,?,?,?,?,?,?)",
        (board_key, event_seq, thread_id, wake_task_id, "enqueued", now_ms, now_ms),
    )
    if cur.rowcount > 0:
        changed["deliveries"] += 1
        report(dry_run, f"board={board_key} thread={thread_id} event={event_seq} 登记 board_deliveries enqueued wake_task={wake_task_id}")


def report(dry_run, msg):
    print(("[dry-run] " if dry_run else "") + msg)


def select_unread_entries(conn, board_key, thread_id, owner_id, coordinator_id, state):
    last_read = int((state.get("readSeqByThread") or {}).get(thread_id) or 0)
    rows = conn.execute("SELECT seq, line FROM board_events WHERE board_key=? ORDER BY seq ASC", (board_key,)).fetchall()
    unread = []
    for seq, line in rows:
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if seq <= last_read or entry.get("kind") in ("read", "wake"):
            continue
        if is_project_board(board_key):
            kind = entry.get("kind")
            if kind == "root":
                continue
            if kind == "reply" and not str(entry.get("targetBotId") or "").strip():
                continue
        if str(entry.get("fromBotId") or "").strip() == owner_id:
            continue
        if entry.get("kind") == "dispatch":
            target = str(entry.get("targetBotId") or "").strip()
            if target and target != owner_id and not (coordinator_id and owner_id == coordinator_id):
                continue
        unread.append((seq, entry))
    return unread


def migrate(conn, dry_run, now):
    conn.execute("BEGIN IMMEDIATE")
    try:
        version = conn.execute("PRAGMA user_version").fetchone()[0]
        if version not in (2, 3):
            raise RuntimeError(f"仅支持 schema v2 或 v3 数据库，当前 user_version={version}")
        changed = {
            "flags": 0, "tasks": 0, "events": 0, "deliveries": 0, "dropped": 0, "boards": 0,
            "deferred_v2": 0, "has_board_deliveries": table_exists(conn, "board_deliveries"),
        }
        now_ms = int(now.timestamp() * 1000)
        boards = conn.execute("SELECT board_key, last_seq, body FROM board_state ORDER BY board_key ASC").fetchall()
        for board_key, row_last_seq, raw_body in boards:
            try:
                body = json.loads(raw_body or "{}")
            except ValueError:
                continue
            if not isinstance(body, dict):
                continue
            by_thread = body.get(LEGACY_WAKE_BY_THREAD)
            if not isinstance(by_thread, dict):
                continue
            requester_by_thread = body.get(LEGACY_WAKE_REQUESTER_BY_THREAD)
            if not isinstance(requester_by_thread, dict):
                requester_by_thread = {}
            task_by_thread = body.get(LEGACY_WAKE_TASK_ID_BY_THREAD)
            if not isinstance(task_by_thread, dict):
                task_by_thread = {}
            pending_threads = [tid for tid, pending in sorted(by_thread.items()) if pending and str(tid).strip()]
            if not pending_threads:
                continue
            state = {
                "lastSeq": max(int(row_last_seq or 0), int(body.get("lastSeq") or 0)),
                "readSeqByThread": body.get("readSeqByThread") if isinstance(body.get("readSeqByThread"), dict) else {},
            }
            board_touched = False
            for thread_id in pending_threads:
                changed["flags"] += 1
                board_touched = True
                requester = str(requester_by_thread.get(thread_id) or "").strip()
                flag_task_id = str(task_by_thread.get(thread_id) or "").strip()
                thread_row = conn.execute("SELECT bot_id, status FROM threads WHERE id=?", (thread_id,)).fetchone()
                if not thread_row:
                    changed["dropped"] += 1
                    report(dry_run, f"board={board_key} thread={thread_id} 丢弃：话题不存在")
                    continue
                owner_id, thread_status = thread_row[0], thread_row[1]
                bot_row = conn.execute("SELECT body FROM bots WHERE id=?", (owner_id,)).fetchone()
                if not bot_row:
                    changed["dropped"] += 1
                    report(dry_run, f"board={board_key} thread={thread_id} 丢弃：所属 Bot 不存在")
                    continue
                owner_body = load_json_body(bot_row[0])
                owner_name = str(owner_body.get("name") or "")
                if thread_status != "open":
                    changed["dropped"] += 1
                    report(dry_run, f"board={board_key} thread={thread_id} 丢弃：目标话题已关闭")
                    continue
                if flag_task_id:
                    wake_row = conn.execute(
                        "SELECT seq, line FROM board_events WHERE board_key=? AND kind='wake' AND task_id=? ORDER BY seq ASC LIMIT 1",
                        (board_key, flag_task_id),
                    ).fetchone()
                    wake_entry = None
                    if wake_row:
                        try:
                            wake_entry = json.loads(wake_row[1])
                        except ValueError:
                            wake_entry = {}
                    existing = conn.execute("SELECT status, thread_id, body FROM tasks WHERE id=?", (flag_task_id,)).fetchone()
                    task_exists = existing is not None
                    if task_exists:
                        existing_status = existing[0]
                        existing_body = load_json_body(existing[2])
                        existing_thread = str(existing_body.get("threadId") or existing[1] or "")
                        if existing_status not in ("queued", "running"):
                            changed["dropped"] += 1
                            report(dry_run, f"board={board_key} thread={thread_id} task={flag_task_id} 丢弃：任务已处于终态 {existing_status}")
                            continue
                        if existing_thread != thread_id:
                            changed["dropped"] += 1
                            report(dry_run, f"board={board_key} thread={thread_id} task={flag_task_id} 丢弃：任务归属话题 {existing_thread} 不一致")
                            continue
                    if wake_row:
                        event_seq = wake_row[0]
                    else:
                        event_seq = append_wake_event(conn, board_key, state, flag_task_id, owner_id, owner_name, thread_id, now, changed)
                    if not task_exists:
                        turn_id = str((wake_entry or {}).get("turnId") or "")
                        parent_task_id = str((wake_entry or {}).get("parentTaskId") or "")
                        depth = int((wake_entry or {}).get("depth") or 0)
                        prompt = str((wake_entry or {}).get("text") or WAKE_PROMPT)
                        wake_sender = str((wake_entry or {}).get("fromBotId") or "")
                        sender_id = wake_sender if wake_sender and wake_sender != BOARD_USER_ACTOR_ID else ""
                        from_bot = requester if requester and requester != owner_id else ""
                        insert_task(conn, board_key, owner_id, owner_name, thread_id, flag_task_id, sender_id, from_bot,
                                    parent_task_id, turn_id, depth, prompt, now, changed)
                        report(dry_run, f"board={board_key} thread={thread_id} 创建 queued 唤醒任务 {flag_task_id}")
                    insert_board_delivery(conn, board_key, event_seq, thread_id, flag_task_id, now_ms, changed, dry_run)
                    continue
                coordinator_id = str(body.get("coordinatorBotId") or "").strip() or requester
                unread = select_unread_entries(conn, board_key, thread_id, owner_id, coordinator_id, state)
                if not unread:
                    changed["dropped"] += 1
                    report(dry_run, f"board={board_key} thread={thread_id} 丢弃：无对应未读事件")
                    continue
                latest_seq, latest = unread[-1]
                prompt = str(latest.get("text") or "")
                parent_task_id = str(latest.get("taskId") or "")
                if len(unread) > 1:
                    prompt = MERGED_WAKE_PROMPT_FMT % len(unread)
                    parent_task_id = ""
                sender_id = str(latest.get("fromBotId") or "").strip() or coordinator_id
                turn_id = str(latest.get("turnId") or "")
                depth = int(latest.get("depth") or 0) + 1
                from_bot = requester if requester and requester != owner_id else ""
                task_id = new_task_id(now)
                insert_task(conn, board_key, owner_id, owner_name, thread_id, task_id, sender_id, from_bot,
                            parent_task_id, turn_id, depth, prompt, now, changed)
                report(dry_run, f"board={board_key} thread={thread_id} 合并 {len(unread)} 条未读事件创建 queued 唤醒任务 {task_id}")
                for seq, _entry in unread:
                    insert_board_delivery(conn, board_key, seq, thread_id, task_id, now_ms, changed, dry_run)
            if board_touched:
                body.pop(LEGACY_WAKE_BY_THREAD, None)
                body.pop(LEGACY_WAKE_REQUESTER_BY_THREAD, None)
                body.pop(LEGACY_WAKE_TASK_ID_BY_THREAD, None)
                body["lastSeq"] = state["lastSeq"]
                conn.execute(
                    "UPDATE board_state SET last_seq=?, body=? WHERE board_key=?",
                    (state["lastSeq"], json_dumps(body), board_key),
                )
                changed["boards"] += 1
        if changed["flags"] > 0:
            next_meta_seq(conn, "commit_seq")
        if dry_run:
            conn.execute("ROLLBACK")
            print(
                f"dry-run 完成（已回滚）：boards={changed['boards']} flags={changed['flags']} "
                f"tasks={changed['tasks']} events={changed['events']} deliveries={changed['deliveries']} "
                f"dropped={changed['dropped']} v2_deferred={changed['deferred_v2']}"
            )
        else:
            conn.execute("COMMIT")
            print(
                f"迁移完成：boards={changed['boards']} flags={changed['flags']} "
                f"tasks={changed['tasks']} events={changed['events']} deliveries={changed['deliveries']} "
                f"dropped={changed['dropped']} v2_deferred={changed['deferred_v2']}"
            )
        return changed
    except Exception:
        try:
            conn.execute("ROLLBACK")
        except sqlite3.Error:
            pass
        raise


def parse_args(argv):
    parser = argparse.ArgumentParser(description="迁移旧版看板挂起唤醒标记到 schema v3")
    parser.add_argument("--home", help="LuluBot 数据目录（默认 LULUBOT_HOME 或 ~/.lulubot）")
    parser.add_argument("--db", help="直接指定 lulubot.db 路径（优先于 --home）")
    parser.add_argument("--dry-run", action="store_true", help="仅打印将执行的变更并回滚，不修改数据库")
    return parser.parse_args(argv)


def acquire_instance_lock(home):
    run_dir = os.path.join(home, "run")
    os.makedirs(run_dir, exist_ok=True)
    lock_path = os.path.join(run_dir, "server.sock.lock")
    fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o644)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(fd)
        raise RuntimeError(f"检测到 LuluBot server 正在运行（{lock_path} 被占用），请先停止 server 再执行迁移")
    return fd


def main(argv=None):
    args = parse_args(argv)
    if args.db:
        db_path = os.path.abspath(args.db)
        if args.home:
            home = os.path.abspath(args.home)
        else:
            parent = os.path.dirname(db_path)
            home = os.path.dirname(parent) if os.path.basename(parent) == "state" else parent
    else:
        home = os.path.abspath(args.home or os.environ.get("LULUBOT_HOME") or os.path.join(os.path.expanduser("~"), ".lulubot"))
        db_path = os.path.join(home, "state", "lulubot.db")
    if not os.path.isfile(db_path):
        print(f"数据库不存在：{db_path}", file=sys.stderr)
        return 1
    lock_fd = None
    conn = None
    try:
        lock_fd = acquire_instance_lock(home)
        conn = sqlite3.connect(db_path, isolation_level=None, timeout=5)
        conn.execute("PRAGMA busy_timeout=5000")
        conn.execute("PRAGMA foreign_keys=ON")
        migrate(conn, args.dry_run, datetime.datetime.now(datetime.timezone.utc))
    except (sqlite3.Error, RuntimeError) as exc:
        print(f"迁移失败：{exc}", file=sys.stderr)
        return 1
    finally:
        if conn is not None:
            conn.close()
        if lock_fd is not None:
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
            finally:
                os.close(lock_fd)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
