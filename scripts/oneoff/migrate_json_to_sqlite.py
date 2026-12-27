#!/usr/bin/env python3
"""一次性旧版 JSON 数据迁移到 SQLite（不进 Go 构建，仅用 Python 标准库）。"""
import argparse, calendar, copy, datetime, fcntl, json, math, os, re, sqlite3, subprocess, sys, time
DDL = "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);CREATE TABLE bots (id TEXT PRIMARY KEY, is_lead INTEGER NOT NULL DEFAULT 0, created_ms INTEGER NOT NULL, ord INTEGER NOT NULL, body TEXT NOT NULL);CREATE TABLE projects (id TEXT PRIMARY KEY, ord INTEGER NOT NULL, body TEXT NOT NULL);CREATE TABLE threads (id TEXT PRIMARY KEY, bot_id TEXT NOT NULL REFERENCES bots(id) ON DELETE CASCADE, project_id TEXT, kind TEXT NOT NULL, status TEXT NOT NULL, ord INTEGER NOT NULL, body TEXT NOT NULL);CREATE INDEX threads_bot ON threads(bot_id); CREATE INDEX threads_project ON threads(project_id) WHERE project_id IS NOT NULL;CREATE TABLE tasks (id TEXT PRIMARY KEY, seq INTEGER NOT NULL UNIQUE, thread_id TEXT NOT NULL, bot_id TEXT NOT NULL, status TEXT NOT NULL, parent_task_id TEXT, root_task_id TEXT, created_ms INTEGER NOT NULL, archived INTEGER NOT NULL DEFAULT 0, body TEXT NOT NULL);CREATE INDEX tasks_active ON tasks(archived, created_ms DESC, seq DESC); CREATE INDEX tasks_thread ON tasks(thread_id, created_ms, seq); CREATE INDEX tasks_bot ON tasks(bot_id);CREATE INDEX tasks_pending ON tasks(status) WHERE status IN ('queued','running'); CREATE INDEX tasks_parent ON tasks(parent_task_id) WHERE parent_task_id IS NOT NULL; CREATE INDEX tasks_root ON tasks(root_task_id) WHERE root_task_id IS NOT NULL;CREATE TABLE surfaces (id TEXT PRIMARY KEY, bot_id TEXT NOT NULL, thread_id TEXT, task_id TEXT, archived_task_id TEXT, status TEXT NOT NULL, mode TEXT NOT NULL, updated_ms INTEGER NOT NULL, archived INTEGER NOT NULL DEFAULT 0, ord INTEGER NOT NULL, body TEXT NOT NULL);CREATE INDEX surfaces_live ON surfaces(archived, status, updated_ms DESC); CREATE INDEX surfaces_task ON surfaces(task_id); CREATE INDEX surfaces_archived_task ON surfaces(archived_task_id) WHERE archived_task_id IS NOT NULL; CREATE INDEX surfaces_bot ON surfaces(bot_id);CREATE TABLE schedules (id TEXT PRIMARY KEY, bot_id TEXT NOT NULL, thread_id TEXT, created_ms INTEGER NOT NULL, ord INTEGER NOT NULL, body TEXT NOT NULL);CREATE INDEX schedules_bot ON schedules(bot_id); CREATE TABLE read_cursors (thread_id TEXT PRIMARY KEY, read_at_us INTEGER NOT NULL);CREATE TABLE board_state (board_key TEXT PRIMARY KEY, last_seq INTEGER NOT NULL DEFAULT 0, body TEXT NOT NULL);CREATE TABLE board_events (board_key TEXT NOT NULL REFERENCES board_state(board_key) ON DELETE CASCADE, seq INTEGER NOT NULL, kind TEXT NOT NULL, task_id TEXT, parent_task_id TEXT, from_thread_id TEXT, target_thread_id TEXT, turn_id TEXT, dedup_key TEXT, line TEXT NOT NULL, PRIMARY KEY (board_key, seq)) WITHOUT ROWID;CREATE UNIQUE INDEX board_events_dedup ON board_events(board_key, dedup_key) WHERE dedup_key <> ''; CREATE INDEX board_events_task ON board_events(task_id); CREATE INDEX board_events_parent ON board_events(parent_task_id) WHERE parent_task_id IS NOT NULL;"
LEGACY_STATE_FILES = ["bots.json", "projects.json", "threads.json", "tasks.json", "surfaces.json", "schedules.json", "read-cursors.json"]; BOARD_KEY_RE = re.compile(r"^[A-Za-z0-9_-]+$")
TS_RE = re.compile(r"^(\d{4}-\d{2}-\d{2}[Tt]\d{2}:\d{2}:\d{2})(?:\.(\d+))?([Zz]|[+-]\d{2}:\d{2})$")
ZERO_MS = -62135596800000  # Go time.Time 零值的毫秒时间戳
JSON = lambda v: json.dumps(v, ensure_ascii=False, separators=(",", ":"))
def now_ms(raw):
    if not raw: return ZERO_MS
    m = TS_RE.match(str(raw).strip())
    if not m: raise ValueError(f"非法时间戳: {raw!r}")
    tz = "+00:00" if m.group(3) in ("Z", "z") else m.group(3)
    sec = calendar.timegm(datetime.datetime.fromisoformat(m.group(1).replace("t", "T") + tz).utctimetuple())
    return sec * 1000 + (int((m.group(2) or "")[:9].ljust(9, "0")) + 500_000) // 1_000_000
def within(root, path):
    try: return os.path.commonpath([root, path]) == root
    except ValueError: return False
def safe_path(home, path, label):
    if not path: return ""
    ap = os.path.abspath(path if os.path.isabs(path) else os.path.join(home, path))
    if not within(os.path.abspath(home), ap): raise SystemExit(f"{label} 越界: {path}")
    if os.path.lexists(ap) and (os.path.islink(ap) or not within(os.path.realpath(home), os.path.realpath(ap))): raise SystemExit(f"{label} 软链越界或不能是软链: {path}")
    return ap
def read_json(home, path, default, strict=False, label=""):
    safe_path(home, path, label or path)
    if not os.path.exists(path): return default
    data = open(path, "rb").read()
    if not data.strip():
        if strict: raise SystemExit(f"解析 {path} 失败: 空文件")
        return default
    try: return json.loads(data.decode("utf-8"))
    except Exception as e: raise SystemExit(f"解析 {path} 失败: {e}")
def lossy_list(home, path, label, anoms):
    if not os.path.exists(path): return []
    safe_path(home, path, label)
    raw = open(path, "rb").read()
    if not raw.strip(): return []
    try: data = json.loads(raw.decode("utf-8"))
    except Exception as e: raise SystemExit(f"解析 {path} 失败: {e}")
    if data is None: return []
    if not isinstance(data, list): raise SystemExit(f"解析 {path} 失败: 顶层不是数组")
    out = []
    for i, x in enumerate(data):
        if isinstance(x, dict): out.append(x)
        else: anoms.append(("invalid_record", label, f"#{i+1}", "记录不是 JSON 对象，已跳过"))
    return out
def skip(anoms, entity, rid, detail, cat="orphan"): anoms.append((cat, entity, rid, detail))
def main():
    ap = argparse.ArgumentParser(description="LuluBot 旧版 JSON 状态一次性迁移到 SQLite"); ap.add_argument("--home", default=None, help="数据目录（默认 LULUBOT_HOME 或 ~/.lulubot）"); ap.add_argument("--cleanup", action="store_true", help="迁移后删除旧 JSON、history.jsonl 与 board-state.json"); ap.add_argument("--strict", action="store_true", help="存在孤儿/非法记录时直接报错退出")
    args = ap.parse_args(); home = os.path.abspath(args.home or os.environ.get("LULUBOT_HOME") or os.path.join(os.path.expanduser("~"), ".lulubot"))
    state_dir, run_dir = os.path.join(home, "state"), os.path.join(home, "run")
    db_path, tmp_path, schema_path = os.path.join(state_dir, "lulubot.db"), os.path.join(state_dir, "lulubot.db.tmp"), os.path.join(state_dir, "schema.json")
    if not os.path.isdir(home): raise SystemExit(f"数据目录不存在: {home}")
    os.makedirs(run_dir, exist_ok=True); lock_fd = os.open(os.path.join(run_dir, "server.sock.lock"), os.O_CREAT | os.O_RDWR, 0o644)
    try: fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError: raise SystemExit("检测到 LuluBot server 正在运行（run/server.sock.lock 被占用），请先停止 server 再迁移")
    try: schema = json.loads(open(schema_path, "rb").read().decode("utf-8"))
    except Exception as e: raise SystemExit(f"读取 {schema_path} 失败（要求 version=2）: {e}")
    if not isinstance(schema, dict) or schema.get("version") != 2:
        raise SystemExit(f"{schema_path} 的 version 必须为 2，实际为 {schema.get('version') if isinstance(schema, dict) else schema!r}")
    if os.path.exists(db_path): raise SystemExit(f"目标数据库已存在，拒绝重复迁移: {db_path}")
    anoms, counts = [], {}
    def strict_list(name):
        v = read_json(home, os.path.join(state_dir, name), [], strict=True, label=name)
        if v is None: v = []
        if not isinstance(v, list): raise SystemExit(f"解析 {name} 失败: 顶层不是数组")
        return v
    bots_raw, projects_raw, threads_raw = strict_list("bots.json"), strict_list("projects.json"), strict_list("threads.json")
    tasks_raw = lossy_list(home, os.path.join(state_dir, "tasks.json"), "task", anoms)
    surfaces_raw = lossy_list(home, os.path.join(state_dir, "surfaces.json"), "surface", anoms)
    schedules_raw = lossy_list(home, os.path.join(state_dir, "schedules.json"), "schedule", anoms)
    bots, bot_ids, bot_raw_by_id = [], set(), {}
    for i, b in enumerate(bots_raw):
        rid = b.get("id") if isinstance(b, dict) else ""
        if not isinstance(rid, str) or not rid: skip(anoms, "bot", f"#{i+1}", "缺少 id", "invalid"); continue
        if rid in bot_ids: skip(anoms, "bot", rid, "重复 Bot ID，保留首次出现", "invalid"); continue
        try: cms = now_ms(b.get("createdAt"))
        except ValueError as e: skip(anoms, "bot", rid, str(e), "invalid"); continue
        bot_ids.add(rid); bot_raw_by_id[rid] = b; bots.append({"id": rid, "is_lead": 1 if b.get("isLead") else 0, "created_ms": cms, "ord": len(bots), "body": JSON(b)})
    counts["bots"] = [len(bots_raw), len(bots)]
    projects, proj_ids = [], set()
    for i, p in enumerate(projects_raw):
        rid = p.get("id") if isinstance(p, dict) else ""
        if not isinstance(rid, str) or not rid: skip(anoms, "project", f"#{i+1}", "缺少 id", "invalid"); continue
        if rid in proj_ids: skip(anoms, "project", rid, "重复项目 ID，保留首次出现", "invalid"); continue
        proj_ids.add(rid); projects.append({"id": rid, "ord": len(projects), "body": JSON(p)})
    counts["projects"] = [len(projects_raw), len(projects)]
    threads_all, seen_thread_ids = [], set()
    for i, t in enumerate(threads_raw):
        rid = t.get("id") if isinstance(t, dict) else ""
        if not isinstance(rid, str) or not rid: skip(anoms, "thread", f"#{i+1}", "缺少 id", "invalid"); continue
        if rid in seen_thread_ids: skip(anoms, "thread", rid, "重复话题 ID，保留首次出现", "invalid"); continue
        if t.get("runDir"): safe_path(home, t.get("runDir"), f"话题 {rid} 的 RunDir")
        seen_thread_ids.add(rid)
        threads_all.append({"id": rid, "bot_id": t.get("botId") or "", "project_id": t.get("projectId") or None, "kind": t.get("kind") or "",
                            "status": t.get("status") or "open", "run_dir": t.get("runDir") or "", "body": JSON(t)})
    kept = []
    for t in threads_all:
        if t["bot_id"] not in bot_ids: skip(anoms, "thread", t["id"], f"所属 Bot {t['bot_id']} 不存在"); continue
        kept.append(t)
    threads = [{"id": t["id"], "bot_id": t["bot_id"], "project_id": t["project_id"], "kind": t["kind"], "status": t["status"], "ord": i, "body": t["body"]} for i, t in enumerate(kept)]
    thread_ids = {t["id"] for t in kept}
    counts["threads"] = [len(threads_raw), len(threads)]
    seq_counter, hist_task_index, archived_tasks, surface_index, archived_surfaces, seen_hist_paths = 0, {}, [], {}, [], set()
    hist_records_total, archived_surface_total = 0, 0
    for t in kept:
        wp = bot_raw_by_id.get(t["id"], {}).get("workspacePath") or ""
        rd = t["run_dir"] if os.path.isabs(t["run_dir"]) else os.path.join(home, t["run_dir"])
        hp = os.path.join(os.path.abspath(rd), "history.jsonl") if t["run_dir"] else (os.path.join(wp, "history.jsonl") if wp else "")
        if not hp: continue
        hp = os.path.abspath(hp)
        if hp in seen_hist_paths: continue
        seen_hist_paths.add(hp)
        safe_path(home, hp, "旧历史文件")
        if not os.path.exists(hp): continue
        data = open(hp, "rb").read()
        lines, unterminated = data.split(b"\n"), len(data) > 0 and not data.endswith(b"\n")
        for idx, raw in enumerate(lines):
            trimmed = raw.strip()
            if not trimmed: continue
            is_tail = unterminated and idx == len(lines) - 1
            try: obj = json.loads(trimmed.decode("utf-8"))
            except Exception:
                anoms.append(("history_tail_dropped" if is_tail else "malformed_history_line", "history", hp, f"第 {idx+1} 行{'未换行残缺尾行已丢弃' if is_tail else '无法解析已跳过'}")); continue
            if isinstance(obj, dict) and isinstance(obj.get("task"), dict) and obj["task"].get("id"): task, surfaces_in = obj["task"], obj.get("surfaces") or []
            elif isinstance(obj, dict) and obj.get("id"): task, surfaces_in = obj, []
            else: anoms.append(("malformed_history_line", "history", hp, f"第 {idx+1} 行缺少 task.id 已跳过")); continue
            tid = str(task.get("id")); hist_records_total += 1
            if not task.get("threadId"): task["threadId"] = t["id"]; anoms.append(("history_thread_id_filled", "task", tid, f"按来源话题补齐 threadId={t['id']}"))
            if task.get("botId") not in bot_ids: skip(anoms, "task", tid, f"历史任务所属 Bot {task.get('botId')} 不存在"); continue
            if task.get("threadId") not in thread_ids: skip(anoms, "task", tid, f"历史任务所属话题 {task.get('threadId')} 不存在"); continue
            try: cms = now_ms(task.get("createdAt"))
            except ValueError as e: skip(anoms, "task", tid, str(e), "invalid"); continue
            seq_counter += 1
            entry = {"task": task, "id": tid, "seq": seq_counter, "created_ms": cms, "status": task.get("status") or "", "archived": 1}
            if tid in hist_task_index:
                anoms.append(("duplicate_history_task", "task", tid, "同 history.jsonl 重复任务 ID，以最后出现为准")); archived_tasks[hist_task_index[tid]] = entry
            else: hist_task_index[tid] = len(archived_tasks); archived_tasks.append(entry)
            for sf in surfaces_in:
                archived_surface_total += 1
                if not isinstance(sf, dict) or not sf.get("id"): anoms.append(("invalid_record", "surface", f"history:{hp}", "历史卡片缺少 id，已跳过")); continue
                sid = str(sf["id"])
                if sid in surface_index:
                    anoms.append(("duplicate_archived_surface", "surface", sid, "历史卡片 ID 重复，以最后出现为准")); archived_surfaces[surface_index[sid]].update({"surface": sf, "archived_task_id": tid})
                else: surface_index[sid] = len(archived_surfaces); archived_surfaces.append({"surface": sf, "archived_task_id": tid, "ord": len(archived_surfaces)})
    counts["archived_surfaces"] = [archived_surface_total, 0]
    active_valid = []
    for item in tasks_raw:
        tid = item.get("id")
        if not isinstance(tid, str) or not tid: anoms.append(("invalid_record", "task", "", "任务缺少 ID，已跳过")); continue
        try: active_valid.append((item, now_ms(item.get("createdAt"))))
        except ValueError as e: skip(anoms, "task", tid, str(e), "invalid")
    seen_rev, active_seq, winning = set(), {}, {}
    for i in range(len(active_valid) - 1, -1, -1):
        tid = active_valid[i][0]["id"]
        if tid in seen_rev: anoms.append(("duplicate_active_task", "task", tid, "tasks.json 重复任务 ID，以最后出现为准")); continue
        seen_rev.add(tid); winning[tid] = i; seq_counter += 1; active_seq[tid] = seq_counter
    active_tasks, seen_active_out = [], set()
    for i, (item, cms) in enumerate(active_valid):
        tid = item["id"]; bot_id, raw_th = item.get("botId") or "", item.get("threadId") or ""
        if winning.get(tid) != i: continue
        if bot_id not in bot_ids: skip(anoms, "task", tid, f"任务所属 Bot {bot_id} 不存在"); continue
        if raw_th and raw_th not in thread_ids: skip(anoms, "task", tid, f"任务所属话题 {raw_th} 不存在"); continue
        if tid in hist_task_index: anoms.append(("active_history_task_conflict", "task", tid, "同一任务 ID 同时在 tasks.json 与 history.jsonl，以 tasks.json(archived=0) 为准"))
        seen_active_out.add(tid)
        active_tasks.append({"task": item, "id": tid, "seq": active_seq[tid], "created_ms": cms, "status": item.get("status") or "", "bot_id": bot_id, "thread_id": raw_th or bot_id, "archived": 0})
    if seen_active_out: archived_tasks = [a for a in archived_tasks if a["id"] not in seen_active_out]
    next_task_seq = seq_counter; counts["active_tasks"], counts["archived_tasks"] = [len(tasks_raw), len(active_tasks)], [hist_records_total, len(archived_tasks)]
    active_map = {}
    for sf in surfaces_raw:
        sid = sf.get("id")
        if not isinstance(sid, str) or not sid: anoms.append(("invalid_record", "surface", "", "卡片缺少 ID，已跳过")); continue
        try: ms = now_ms(sf.get("updatedAt"))
        except ValueError as e: skip(anoms, "surface", sid, str(e), "invalid"); continue
        if sid in active_map: anoms.append(("duplicate_active_surface", "surface", sid, "surfaces.json 重复卡片 ID，以最后出现为准"))
        active_map[sid] = (sf, ms)
    active_surfaces = []
    for sid, (sf, ms) in active_map.items():
        bot_id, th = sf.get("botId") or "", sf.get("threadId") or ""
        if bot_id not in bot_ids: skip(anoms, "surface", sid, f"卡片所属 Bot {bot_id} 不存在"); continue
        if th and th not in thread_ids: skip(anoms, "surface", sid, f"卡片所属话题 {th} 不存在"); continue
        active_surfaces.append({"surface": sf, "id": sid, "ord": len(active_surfaces), "updated_ms": ms})
    archived_surfaces = [e for e in archived_surfaces if e["surface"]["id"] not in active_map or anoms.append(("surface_active_wins", "surface", e["surface"]["id"], "活跃卡片与归档卡片 ID 冲突，以活跃卡片为准")) is not None]
    archived_final = []
    for entry in archived_surfaces:
        sf, sid = entry["surface"], entry["surface"]["id"]
        try: ms = now_ms(sf.get("updatedAt"))
        except ValueError as e: skip(anoms, "surface", sid, str(e), "invalid"); continue
        bot_id, th = sf.get("botId") or "", sf.get("threadId") or ""
        if bot_id not in bot_ids: skip(anoms, "surface", sid, f"归档卡片所属 Bot {bot_id} 不存在"); continue
        if th and th not in thread_ids: skip(anoms, "surface", sid, f"归档卡片所属话题 {th} 不存在"); continue
        entry["ord"], entry["updated_ms"] = len(archived_final), ms; archived_final.append(entry)
    archived_surfaces = archived_final; counts["active_surfaces"], counts["archived_surfaces"][1] = [len(surfaces_raw), len(active_surfaces)], len(archived_surfaces)
    schedules, seen_sched = [], set()
    for i, sc in enumerate(schedules_raw):
        sid = sc.get("id")
        if not isinstance(sid, str) or not sid: skip(anoms, "schedule", f"#{i+1}", "缺少 id", "invalid"); continue
        if sid in seen_sched: skip(anoms, "schedule", sid, "重复定时任务 ID，保留首次出现", "invalid"); continue
        try: cms = now_ms(sc.get("createdAt"))
        except ValueError as e: skip(anoms, "schedule", sid, str(e), "invalid"); continue
        bot_id, th = sc.get("botId") or "", sc.get("threadId") or ""
        if bot_id not in bot_ids: skip(anoms, "schedule", sid, f"定时任务所属 Bot {bot_id} 不存在"); continue
        if th and th not in thread_ids: skip(anoms, "schedule", sid, f"定时任务所属话题 {th} 不存在"); continue
        seen_sched.add(sid); schedules.append((sid, bot_id, th or None, cms, len(schedules), JSON(sc)))
    counts["schedules"] = [len(schedules_raw), len(schedules)]
    cursors_raw, cursors_initialized = {}, False
    cp = os.path.join(state_dir, "read-cursors.json")
    if os.path.exists(cp):
        safe_path(home, cp, "read-cursors.json")
        try:
            raw_c = json.loads(open(cp, "rb").read().decode("utf-8"))
            if not isinstance(raw_c, dict): raise ValueError("顶层不是对象")
            for k, v in raw_c.items():
                if isinstance(v, bool) or not isinstance(v, (int, float)): raise ValueError(f"非数值游标: {k}")
                cursors_raw[k] = v
            cursors_initialized = True
        except Exception as e: anoms.append(("read_cursors_corrupt", "read_cursors", cp, str(e)))
    read_cursors = {}
    for tid, secs in cursors_raw.items():
        if tid not in thread_ids: skip(anoms, "read_cursor", tid, "已读游标对应话题不存在"); continue
        frac, whole = math.modf(float(secs))
        us = math.floor(frac * 1_000_000 + 0.5) if frac >= 0 else math.ceil(frac * 1_000_000 - 0.5)
        read_cursors[tid] = int(whole) * 1_000_000 + us
    counts["read_cursors"] = [len(cursors_raw), len(read_cursors)]
    def is_project_key(key): return key.startswith("prj-")
    def merge_maps(new, old, field, key, typ):
        def check(m):
            if not isinstance(m, dict): raise ValueError(f"{field} 类型非法")
            for k, v in m.items():
                ok = (not isinstance(v, bool) and isinstance(v, int)) if typ == "int" else (isinstance(v, bool) if typ == "bool" else isinstance(v, str))
                if not ok: raise ValueError(f"{field}[{k}] 类型非法")
            return m
        out, new = dict(check(old or {})), check(new or {})
        for k, v in new.items():
            if k in out and out[k] != v: anoms.append(("board_pending_wake_conflict", "board_state", key, f"{field}[{k}] 旧值={out[k]!r} 新值={v!r}（新键优先）"))
            out[k] = v
        return out
    board_dirs = {}
    for root in (os.path.join(home, "bots", "shared"), os.path.join(home, "projects")):
        if not os.path.lexists(root): continue
        if os.path.islink(root): raise SystemExit(f"看板根目录不能是软链: {root}")
        for entry in sorted(os.scandir(root), key=lambda e: e.name):
            key = entry.name
            if not entry.is_dir(follow_symlinks=False) or not BOARD_KEY_RE.match(key) or key in board_dirs: continue
            bp, sp = os.path.join(entry.path, "board.jsonl"), os.path.join(entry.path, "board-state.json")
            if os.path.lexists(bp) or os.path.lexists(sp): board_dirs[key] = entry.path
    boards, board_events_total, board_event_candidates = [], 0, 0
    for key in sorted(board_dirs):
        sp, bp = os.path.join(board_dirs[key], "board-state.json"), os.path.join(board_dirs[key], "board.jsonl")
        state = {"rootTaskId": key, "coordinatorBotId": "", "lastSeq": 0, "wakeCount": 0, "circuitBroken": False, "wakeCountByTurn": {}, "circuitBrokenByTurn": {},
                 "readSeqByThread": {}, "pendingWakeByThread": {}, "pendingWakeRequesterByThread": {}, "pendingWakeTaskIdByThread": {}, "subagents": {}}
        raw_state, has_raw = {}, False
        if os.path.lexists(sp):
            safe_path(home, sp, "看板状态文件")
            try:
                rs = json.loads(open(sp, "rb").read().decode("utf-8"))
                if not isinstance(rs, dict): raise ValueError("顶层不是对象")
                for fld, typ in (("coordinatorBotId", str), ("lastSeq", int), ("wakeCount", int), ("circuitBroken", bool)):
                    if fld in rs and (isinstance(rs[fld], bool) != (typ is bool) or not isinstance(rs[fld], typ)): raise ValueError(f"{fld} 类型非法")
                raw_state, has_raw = rs, True
            except Exception as e: anoms.append(("board_state_corrupt", "board_state", key, str(e))); raw_state, has_raw = {}, False
        st2 = copy.deepcopy(state)
        try:
            st2["coordinatorBotId"], st2["wakeCount"], st2["circuitBroken"] = raw_state.get("coordinatorBotId", "") or "", raw_state.get("wakeCount", 0) or 0, bool(raw_state.get("circuitBroken", False))
            st2["pendingWakeByThread"] = merge_maps(raw_state.get("pendingWakeByThread"), raw_state.get("pendingWakeByBot"), "pendingWakeByThread", key, "bool")
            st2["pendingWakeRequesterByThread"] = merge_maps(raw_state.get("pendingWakeRequesterByThread"), raw_state.get("pendingWakeRequesterByBot"), "pendingWakeRequesterByThread", key, "str")
            for fld in ("pendingWakeTaskIdByThread", "subagents", "wakeCountByTurn", "circuitBrokenByTurn"):
                val = raw_state.get(fld)
                if val is not None:
                    if not isinstance(val, dict): raise ValueError(f"{fld} 类型非法")
                    st2[fld] = copy.deepcopy(val)
            if not is_project_key(key): st2["readSeqByThread"] = merge_maps(raw_state.get("readSeqByThread"), raw_state.get("readSeqByBot"), "readSeqByThread", key, "int")
            if has_raw: st2["lastSeq"] = raw_state.get("lastSeq", 0) or 0
            state = st2
        except Exception as e: anoms.append(("board_state_corrupt", "board_state", key, str(e)))
        entries, kept_lines, seen_seq, seen_dedup = [], [], set(), set()
        if os.path.lexists(bp):
            safe_path(home, bp, "看板日志文件")
            data = open(bp, "rb").read()
            lines, unterminated = data.split(b"\n"), len(data) > 0 and not data.endswith(b"\n")
            for idx, raw in enumerate(lines):
                if idx == len(lines) - 1 and len(raw) == 0: continue
                trimmed = raw.strip()
                if not trimmed: continue
                board_event_candidates += 1
                is_tail = unterminated and idx == len(lines) - 1
                try: entry = json.loads(trimmed.decode("utf-8"))
                except Exception as e:
                    if is_tail: anoms.append(("board_tail_dropped", "board", key, f"第 {idx+1} 行未换行残缺尾行已丢弃")); continue
                    raise SystemExit(f"看板日志损坏：{bp} 第 {idx+1} 行无法解析: {e}")
                if not isinstance(entry, dict) or isinstance(entry.get("seq"), bool) or not isinstance(entry.get("seq"), int) or entry["seq"] <= 0:
                    if is_tail: anoms.append(("board_tail_dropped", "board", key, f"第 {idx+1} 行未换行残缺尾行已丢弃")); continue
                    raise SystemExit(f"看板日志损坏：{bp} 第 {idx+1} 行 seq 非法")
                seq, dk = entry["seq"], entry.get("dedupKey") or ""
                if seq in seen_seq: anoms.append(("board_duplicate_seq", "board", key, f"第 {idx+1} 行 seq={seq} 重复，保留首次出现")); continue
                if dk and dk in seen_dedup: anoms.append(("board_duplicate_dedup_key", "board", key, f"第 {idx+1} 行 dedupKey={dk} 重复，保留首次出现")); continue
                seen_seq.add(seq)
                if dk: seen_dedup.add(dk)
                try: line_str = raw.decode("utf-8")
                except UnicodeDecodeError: raise SystemExit(f"看板日志不是合法 UTF-8：{bp} 第 {idx+1} 行")
                kept_lines.append(line_str); entries.append(entry)
                if seq > state["lastSeq"]: state["lastSeq"] = seq
                kind = entry.get("kind") or ""
                if kind == "read":
                    th, rseq = (entry.get("fromThreadId") or "").strip(), entry.get("readSeq") or 0
                    if th and isinstance(rseq, int) and not isinstance(rseq, bool) and rseq > state["readSeqByThread"].get(th, 0): state["readSeqByThread"][th] = rseq
                elif kind == "wake" and is_project_key(key):
                    turn = entry.get("turnId") or ""
                    if turn: state["wakeCountByTurn"][turn] = state["wakeCountByTurn"].get(turn, 0) + 1
                elif kind == "system" and is_project_key(key):
                    dk2 = entry.get("dedupKey") or ""
                    if dk2.startswith("circuit-break:") and dk2[len("circuit-break:"):]: state["circuitBrokenByTurn"][dk2[len("circuit-break:"):]] = True
        if not state["coordinatorBotId"]: state["coordinatorBotId"] = next((e["fromBotId"] for e in entries if e.get("kind") in ("dispatch", "root") and e.get("fromBotId")), "")
        boards.append({"key": key, "state": state, "entries": entries, "lines": kept_lines}); board_events_total += len(entries)
    counts["boards"], counts["board_events"] = [len(board_dirs), len(boards)], [board_event_candidates, board_events_total]
    for cat, ent, rid, detail in anoms: print(f"[anomaly] {cat} {ent}/{rid}: {detail}", file=sys.stderr)
    if args.strict and any(a[0] in ("orphan", "invalid_record") for a in anoms): raise SystemExit(f"--strict 模式下存在孤儿/非法记录，已中止迁移（共 {len(anoms)} 条异常）")
    ts = time.strftime("%Y%m%d-%H%M%S"); backup, suffix = home.rstrip("/") + f".pre-sqlite-{ts}", 1
    while os.path.exists(backup): backup, suffix = home.rstrip("/") + f".pre-sqlite-{ts}-{suffix}", suffix + 1
    subprocess.run(["cp", "-c", "-R", home, backup] if sys.platform == "darwin" else ["cp", "-a", home, backup], check=True); print(f"backup: {backup}")
    for sfx in ("", "-wal", "-shm", "-journal"):
        if os.path.exists(tmp_path + sfx): os.unlink(tmp_path + sfx)
    conn = sqlite3.connect(tmp_path, isolation_level=None)
    try:
        conn.execute("PRAGMA journal_mode=DELETE"); conn.execute("PRAGMA synchronous=FULL"); conn.execute("PRAGMA foreign_keys=ON"); conn.execute("BEGIN IMMEDIATE")
        for stmt in DDL.split(";"):
            if stmt.strip(): conn.execute(stmt)
        conn.executemany("INSERT INTO bots(id,is_lead,created_ms,ord,body) VALUES(?,?,?,?,?)", [(b["id"], b["is_lead"], b["created_ms"], b["ord"], b["body"]) for b in bots])
        conn.executemany("INSERT INTO projects(id,ord,body) VALUES(?,?,?)", [(p["id"], p["ord"], p["body"]) for p in projects])
        conn.executemany("INSERT INTO threads(id,bot_id,project_id,kind,status,ord,body) VALUES(?,?,?,?,?,?,?)", [(t["id"], t["bot_id"], t["project_id"], t["kind"], t["status"], t["ord"], t["body"]) for t in threads])
        for a in archived_tasks + active_tasks:
            tk = a["task"]
            conn.execute("INSERT INTO tasks(id,seq,thread_id,bot_id,status,parent_task_id,root_task_id,created_ms,archived,body) VALUES(?,?,?,?,?,?,?,?,?,?)",
                         (a["id"], a["seq"], a.get("thread_id") or tk.get("threadId") or tk.get("botId") or "", tk.get("botId") or "", a["status"],
                          tk.get("parentTaskId") if "parentTaskId" in tk else None, tk.get("rootTaskId") if "rootTaskId" in tk else None, a["created_ms"], a["archived"], JSON(tk)))
        for s in active_surfaces:
            sf = s["surface"]
            conn.execute("INSERT INTO surfaces(id,bot_id,thread_id,task_id,archived_task_id,status,mode,updated_ms,archived,ord,body) VALUES(?,?,?,?,NULL,?,?,?,0,?,?)",
                         (s["id"], sf.get("botId") or "", sf.get("threadId") or None, sf.get("taskId") if "taskId" in sf else None, sf.get("status") or "", sf.get("mode") or "", s["updated_ms"], s["ord"], JSON(sf)))
        for s in archived_surfaces:
            sf = s["surface"]
            conn.execute("INSERT INTO surfaces(id,bot_id,thread_id,task_id,archived_task_id,status,mode,updated_ms,archived,ord,body) VALUES(?,?,?,?,?,?,?,?,1,?,?)",
                         (sf["id"], sf.get("botId") or "", sf.get("threadId") or None, sf.get("taskId") if "taskId" in sf else None, s["archived_task_id"], sf.get("status") or "", sf.get("mode") or "", s["updated_ms"], s["ord"], JSON(sf)))
        conn.executemany("INSERT INTO schedules(id,bot_id,thread_id,created_ms,ord,body) VALUES(?,?,?,?,?,?)", schedules)
        conn.executemany("INSERT INTO read_cursors(thread_id,read_at_us) VALUES(?,?)", list(read_cursors.items()))
        conn.executemany("INSERT INTO meta(key,value) VALUES(?,?)", [("next_task_seq", str(next_task_seq)), ("commit_seq", "0"), ("read_cursors_initialized", "1" if cursors_initialized else "0")])
        for b in boards:
            st, body = b["state"], {"rootTaskId": b["state"]["rootTaskId"]}
            if st["coordinatorBotId"]: body["coordinatorBotId"] = st["coordinatorBotId"]
            body.update(lastSeq=st["lastSeq"], wakeCount=st["wakeCount"])
            if st["circuitBroken"]: body["circuitBroken"] = True
            if st["wakeCountByTurn"]: body["wakeCountByTurn"] = st["wakeCountByTurn"]
            if st["circuitBrokenByTurn"]: body["circuitBrokenByTurn"] = st["circuitBrokenByTurn"]
            body["readSeqByThread"] = st["readSeqByThread"]
            for fld in ("pendingWakeByThread", "pendingWakeRequesterByThread", "pendingWakeTaskIdByThread", "subagents"):
                if st[fld]: body[fld] = st[fld]
            conn.execute("INSERT INTO board_state(board_key,last_seq,body) VALUES(?,?,?)", (b["key"], st["lastSeq"], JSON(body)))
            for e, line in zip(b["entries"], b["lines"]):
                conn.execute("INSERT INTO board_events(board_key,seq,kind,task_id,parent_task_id,from_thread_id,target_thread_id,turn_id,dedup_key,line) VALUES(?,?,?,?,?,?,?,?,?,?)",
                             (b["key"], e["seq"], e.get("kind") or "", e.get("taskId") or None, e.get("parentTaskId") or None, e.get("fromThreadId") or None, e.get("targetThreadId") or None, e.get("turnId") or None, e.get("dedupKey") or "", line))
        conn.execute("PRAGMA user_version = 1"); conn.execute("COMMIT")
        table_want = {"bots": len(bots), "projects": len(projects), "threads": len(threads), "schedules": len(schedules), "read_cursors": len(read_cursors), "board_state": len(boards), "board_events": board_events_total,
                      "tasks_active": len(active_tasks), "tasks_archived": len(archived_tasks), "surfaces_active": len(active_surfaces), "surfaces_archived": len(archived_surfaces)}
        for tbl in ("bots", "projects", "threads", "schedules", "read_cursors", "board_state", "board_events"):
            if conn.execute(f"SELECT COUNT(*) FROM {tbl}").fetchone()[0] != table_want.pop(tbl): raise SystemExit(f"自检失败：{tbl} 计数不符")
        for key, tbl, where in (("tasks_active", "tasks", "archived=0"), ("tasks_archived", "tasks", "archived=1"), ("surfaces_active", "surfaces", "archived=0"), ("surfaces_archived", "surfaces", "archived=1")):
            if conn.execute(f"SELECT COUNT(*) FROM {tbl} WHERE {where}").fetchone()[0] != table_want.pop(key): raise SystemExit(f"自检失败：{key} 计数不符")
        if conn.execute("PRAGMA integrity_check").fetchall() != [("ok",)]: raise SystemExit("自检失败：integrity_check 非 ok")
        if conn.execute("PRAGMA foreign_key_check").fetchall(): raise SystemExit("自检失败：foreign_key_check 非空")
    finally: conn.close()
    os.chmod(tmp_path, 0o600); fd = os.open(tmp_path, os.O_RDONLY)
    try: os.fsync(fd)
    finally: os.close(fd)
    os.replace(tmp_path, db_path)
    for sfx in ("-wal", "-shm"):
        if os.path.exists(tmp_path + sfx): os.unlink(tmp_path + sfx)
    dfd = os.open(os.path.dirname(db_path), os.O_RDONLY)
    try: os.fsync(dfd)
    finally: os.close(dfd)
    marker = schema_path + ".tmp"
    with open(marker, "w", encoding="utf-8") as f: f.write('{"version":3,"storage":"sqlite"}'); f.flush(); os.fsync(f.fileno())
    os.replace(marker, schema_path)
    print(f"{'entity':<22}{'source':>10}{'imported':>12}{'skipped':>10}")
    for name in ("bots", "projects", "threads", "active_tasks", "archived_tasks", "active_surfaces", "archived_surfaces", "schedules", "read_cursors", "boards", "board_events"):
        src, imp = counts.get(name, [0, 0]); print(f"{name:<22}{src:>10}{imp:>12}{src-imp:>10}")
    print(f"integrity_check=ok foreign_key_check=ok anomalies={len(anoms)}")
    if args.cleanup:
        removed = 0
        for name in LEGACY_STATE_FILES + ["agent-sessions.json"]:
            p = os.path.join(state_dir, name)
            if os.path.isfile(p) and not os.path.islink(p): os.unlink(p); removed += 1
        for root, dirs, files in os.walk(home, followlinks=False):
            for fn in files:
                p = os.path.join(root, fn)
                if fn in ("history.jsonl", "board-state.json") and not os.path.islink(p) and os.path.isfile(p): os.unlink(p); removed += 1
        print(f"cleanup: removed {removed} legacy files")
    print("migration ok"); os.close(lock_fd)
if __name__ == "__main__": main()
