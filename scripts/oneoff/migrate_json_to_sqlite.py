#!/usr/bin/env python3
"""一次性旧版 JSON 数据迁移到 SQLite（不进 Go 构建，仅用 Python 标准库）。"""
import argparse, calendar, copy, datetime, fcntl, json, math, os, re, sqlite3, stat, subprocess, sys, time
DDL = "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);CREATE TABLE bots (id TEXT PRIMARY KEY, is_lead INTEGER NOT NULL DEFAULT 0, created_ms INTEGER NOT NULL, ord INTEGER NOT NULL, body TEXT NOT NULL);CREATE TABLE projects (id TEXT PRIMARY KEY, ord INTEGER NOT NULL, body TEXT NOT NULL);CREATE TABLE threads (id TEXT PRIMARY KEY, bot_id TEXT NOT NULL REFERENCES bots(id) ON DELETE CASCADE, project_id TEXT, kind TEXT NOT NULL, status TEXT NOT NULL, ord INTEGER NOT NULL, body TEXT NOT NULL);CREATE INDEX threads_bot ON threads(bot_id); CREATE INDEX threads_project ON threads(project_id) WHERE project_id IS NOT NULL;CREATE TABLE tasks (id TEXT PRIMARY KEY, seq INTEGER NOT NULL UNIQUE, thread_id TEXT NOT NULL, bot_id TEXT NOT NULL, status TEXT NOT NULL, parent_task_id TEXT, root_task_id TEXT, created_ms INTEGER NOT NULL, archived INTEGER NOT NULL DEFAULT 0, body TEXT NOT NULL);CREATE INDEX tasks_active ON tasks(archived, created_ms DESC, seq DESC); CREATE INDEX tasks_thread ON tasks(thread_id, created_ms, seq); CREATE INDEX tasks_bot ON tasks(bot_id);CREATE INDEX tasks_pending ON tasks(status) WHERE status IN ('queued','running'); CREATE INDEX tasks_parent ON tasks(parent_task_id) WHERE parent_task_id IS NOT NULL; CREATE INDEX tasks_root ON tasks(root_task_id) WHERE root_task_id IS NOT NULL;CREATE TABLE surfaces (id TEXT PRIMARY KEY, bot_id TEXT NOT NULL, thread_id TEXT, task_id TEXT, archived_task_id TEXT, status TEXT NOT NULL, mode TEXT NOT NULL, updated_ms INTEGER NOT NULL, archived INTEGER NOT NULL DEFAULT 0, ord INTEGER NOT NULL, body TEXT NOT NULL);CREATE INDEX surfaces_live ON surfaces(archived, status, updated_ms DESC); CREATE INDEX surfaces_task ON surfaces(task_id); CREATE INDEX surfaces_archived_task ON surfaces(archived_task_id) WHERE archived_task_id IS NOT NULL; CREATE INDEX surfaces_bot ON surfaces(bot_id);CREATE TABLE schedules (id TEXT PRIMARY KEY, bot_id TEXT NOT NULL, thread_id TEXT, created_ms INTEGER NOT NULL, ord INTEGER NOT NULL, body TEXT NOT NULL);CREATE INDEX schedules_bot ON schedules(bot_id); CREATE TABLE read_cursors (thread_id TEXT PRIMARY KEY, read_at_us INTEGER NOT NULL);CREATE TABLE board_state (board_key TEXT PRIMARY KEY, last_seq INTEGER NOT NULL DEFAULT 0, body TEXT NOT NULL);CREATE TABLE board_events (board_key TEXT NOT NULL REFERENCES board_state(board_key) ON DELETE CASCADE, seq INTEGER NOT NULL, kind TEXT NOT NULL, task_id TEXT, parent_task_id TEXT, from_thread_id TEXT, target_thread_id TEXT, turn_id TEXT, dedup_key TEXT, line TEXT NOT NULL, PRIMARY KEY (board_key, seq)) WITHOUT ROWID;CREATE UNIQUE INDEX board_events_dedup ON board_events(board_key, dedup_key) WHERE dedup_key <> ''; CREATE INDEX board_events_task ON board_events(task_id); CREATE INDEX board_events_parent ON board_events(parent_task_id) WHERE parent_task_id IS NOT NULL;"
LEGACY_STATE_FILES = ["bots.json", "projects.json", "threads.json", "tasks.json", "surfaces.json", "schedules.json", "read-cursors.json"]; BOARD_KEY_RE = re.compile(r"^[A-Za-z0-9_-]+$")
TS_RE = re.compile(r"^(\d{4}-\d{2}-\d{2}[Tt]\d{2}:\d{2}:\d{2})(?:\.(\d+))?([Zz]|[+-]\d{2}:\d{2})$")
ZERO_MS = -62135596800000  # Go time.Time 零值的毫秒时间戳
JSON = lambda v: json.dumps(v, ensure_ascii=False, separators=(",", ":"))
TS_KEYS = {"createdAt", "updatedAt", "completedAt", "startedAt", "lastActiveAt", "lastFiredAt", "nextFireAt", "fireAt", "archivedAt", "timestamp", "ts", "statusSince", "keyExpiry", "since", "fiveHourResetsAt", "sevenDayResetsAt"}
# 允许写入 SQLite v1 的可选工具组白名单（含 JSON 时代合法旧名 magpieImage / magpieVideo，改名统一由 Go migrateSQLiteV2 负责；真正未知组名拒绝导入）。
OPTIONAL_TOOL_GROUPS = {"cards", "artifacts", "collaboration", "schedules", "subagents", "memory", "appleServices", "artifactImage", "artifactVideo", "magpieImage", "magpieVideo", "magpieSearch"}
TS_SKIP_SUBTREES = {"data", "context", "components"}
BENIGN_ANOMS = {"history_thread_id_filled"}
def now_ms(raw):
    if raw is None: return ZERO_MS
    if not isinstance(raw, str): raise ValueError(f"非法时间戳: {raw!r}")
    m = TS_RE.match(raw.strip())
    if not m: raise ValueError(f"非法时间戳: {raw!r}")
    tz = "+00:00" if m.group(3) in ("Z", "z") else m.group(3)
    sec = calendar.timegm(datetime.datetime.fromisoformat(m.group(1).replace("t", "T") + tz).utctimetuple())
    return sec * 1000 + (int((m.group(2) or "")[:9].ljust(9, "0")) + 500_000) // 1_000_000
def validate_ts(obj, label):
    def walk(v, path):
        if isinstance(v, dict):
            for k, x in v.items():
                if k in TS_SKIP_SUBTREES: continue
                if k in TS_KEYS and x is not None:
                    if not isinstance(x, str): raise SystemExit(f"非法时间戳 {label} {path}.{k}: {x!r}")
                    try: now_ms(x)
                    except ValueError as e: raise SystemExit(f"非法时间戳 {label} {path}.{k}: {e}")
                walk(x, f"{path}.{k}")
        elif isinstance(v, list):
            for i, x in enumerate(v): walk(x, f"{path}[{i}]")
    walk(obj, "$")
def validate_disabled_tool_groups(bot, bid):
    if "disabledToolGroups" not in bot: return
    groups = bot.get("disabledToolGroups")
    if groups is None: return
    if not isinstance(groups, list): raise SystemExit(f"Bot {bid} 的 disabledToolGroups 不是数组")
    for group in groups:
        if not isinstance(group, str): raise SystemExit(f"Bot {bid} 的 disabledToolGroups 含非字符串项: {group!r}")
        if group != "core" and group not in OPTIONAL_TOOL_GROUPS:
            raise SystemExit(f"Bot {bid} 的 disabledToolGroups 含未知工具组: {group!r}")
def validate_schedule(sc, label):
    validate_ts(sc, label)
    kind = sc.get("kind")
    if not isinstance(kind, dict): raise SystemExit(f"非法定时任务 {label}: kind 不是对象")
    typ = kind.get("type")
    if typ == "cron":
        if not isinstance(kind.get("expression"), str): raise SystemExit(f"非法定时任务 {label}: cron 缺少 expression")
    elif typ == "once":
        if kind.get("fireAt") is None: raise SystemExit(f"非法定时任务 {label}: once 缺少 fireAt")
    else: raise SystemExit(f"非法定时任务 {label}: 未知 kind.type={typ!r}")
def file_sig(path):
    try: st = os.lstat(path)
    except OSError: return None
    return (st.st_mtime_ns, st.st_size) if stat.S_ISREG(st.st_mode) else None
def track_candidate(candidates, path):
    sig = file_sig(path)
    if sig is not None: candidates[os.path.abspath(path)] = sig
def has_symlink_component(home, path):
    root, ap = os.path.abspath(home), os.path.abspath(path)
    if not within(root, ap): return True
    rel = os.path.relpath(ap, root)
    if rel in ("", "."): return False
    cur = root
    for part in rel.split(os.sep):
        cur = os.path.join(cur, part)
        if os.path.islink(cur): return True
    return False
def cleanup_whitelist(home, state_dir, bot_raw_by_id, thread_ids, board_dirs):
    allowed = {os.path.abspath(os.path.join(state_dir, n)) for n in LEGACY_STATE_FILES + ["agent-sessions.json"]}
    bots_root = os.path.abspath(os.path.join(home, "bots"))
    for b in bot_raw_by_id.values():
        wp = b.get("workspacePath") if isinstance(b, dict) else None
        if not isinstance(wp, str) or not wp.strip(): continue
        ap = os.path.abspath(wp if os.path.isabs(wp) else os.path.join(home, wp))
        if os.path.dirname(ap) == bots_root and os.path.basename(ap): allowed.add(os.path.join(ap, "history.jsonl"))
    threads_root = os.path.abspath(os.path.join(home, "threads"))
    for tid in thread_ids:
        if isinstance(tid, str) and tid and "/" not in tid and tid not in (".", ".."): allowed.add(os.path.join(threads_root, tid, "history.jsonl"))
    shared_root, projects_root = os.path.abspath(os.path.join(home, "bots", "shared")), os.path.abspath(os.path.join(home, "projects"))
    for key, d in board_dirs.items():
        ep = os.path.abspath(d)
        if os.path.dirname(ep) in (shared_root, projects_root) and os.path.basename(ep) == key: allowed.add(os.path.join(ep, "board-state.json"))
    return allowed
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
    if not os.path.exists(path): return 0, [], False
    safe_path(home, path, label)
    raw = open(path, "rb").read()
    if not raw.strip():
        anoms.append(("empty_json_file", label, path, "JSON 文件为空（零字节或纯空白），已按损坏处理"))
        return 0, [], True
    try: data = json.loads(raw.decode("utf-8"))
    except Exception as e: raise SystemExit(f"解析 {path} 失败: {e}")
    if data is None: return 0, [], False
    if not isinstance(data, list): raise SystemExit(f"解析 {path} 失败: 顶层不是数组")
    out = []
    for i, x in enumerate(data):
        if isinstance(x, dict): out.append(x)
        else: anoms.append(("invalid_record", label, f"#{i+1}", "记录不是 JSON 对象，已跳过"))
    return len(data), out, False
def skip(anoms, entity, rid, detail, cat="orphan"): anoms.append((cat, entity, rid, detail))
def main():
    ap = argparse.ArgumentParser(description="LuluBot 旧版 JSON 状态一次性迁移到 SQLite")
    ap.add_argument("--home", default=None, help="数据目录（默认 LULUBOT_HOME 或 ~/.lulubot）")
    ap.add_argument("--cleanup", action="store_true", help="迁移后仅删除本次迁移精确记录且 mtime/size 未变的托管源文件")
    ap.add_argument("--strict", action="store_true", help="存在任一非无损规范化异常时直接报错退出")
    ap.add_argument("--verify-bin", required=True, help="必填：切换前调用该 lulubot 二进制执行 store-check --db 做 Go 全表解码核验")
    args = ap.parse_args()
    if not str(args.verify_bin).strip(): raise SystemExit("--verify-bin 必填且必须指向可执行二进制")
    verify_bin = os.path.abspath(args.verify_bin)
    if not (os.path.isfile(verify_bin) and os.access(verify_bin, os.X_OK)):
        raise SystemExit(f"Go 全表解码核验失败：--verify-bin 不可执行: {verify_bin}")
    home = os.path.abspath(args.home or os.environ.get("LULUBOT_HOME") or os.path.join(os.path.expanduser("~"), ".lulubot"))
    state_dir, run_dir = os.path.join(home, "state"), os.path.join(home, "run")
    db_path, tmp_path, schema_path = os.path.join(state_dir, "lulubot.db"), os.path.join(state_dir, "lulubot.db.tmp"), os.path.join(state_dir, "schema.json")
    if not os.path.isdir(home): raise SystemExit(f"数据目录不存在: {home}")
    os.makedirs(run_dir, exist_ok=True)
    lock_fd = os.open(os.path.join(run_dir, "server.sock.lock"), os.O_CREAT | os.O_RDWR, 0o644)
    try: fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError: raise SystemExit("检测到 LuluBot server 正在运行（run/server.sock.lock 被占用），请先停止 server 再迁移")
    try: schema = json.loads(open(schema_path, "rb").read().decode("utf-8"))
    except Exception as e: raise SystemExit(f"读取 {schema_path} 失败（要求 version=2）: {e}")
    if not isinstance(schema, dict) or schema.get("version") != 2:
        raise SystemExit(f"{schema_path} 的 version 必须为 2，实际为 {schema.get('version') if isinstance(schema, dict) else schema!r}")
    if os.path.exists(db_path): raise SystemExit(f"目标数据库已存在，拒绝重复迁移: {db_path}")
    anoms, counts, candidates, dirty = [], {}, {}, set()
    def mark_dirty(path):
        if path: dirty.add(os.path.abspath(path))
    def strict_list(name):
        path = os.path.join(state_dir, name)
        safe_path(home, path, name)
        if not os.path.exists(path): return []
        raw = open(path, "rb").read()
        if not raw.strip():
            anoms.append(("empty_json_file", name, path, "JSON 文件为空（零字节或纯空白），已按损坏处理")); mark_dirty(path); return []
        try: v = json.loads(raw.decode("utf-8"))
        except Exception as e: raise SystemExit(f"解析 {name} 失败: {e}")
        track_candidate(candidates, path)
        if v is None: v = []
        if not isinstance(v, list): raise SystemExit(f"解析 {name} 失败: 顶层不是数组")
        return v
    def lossy_state(name, label):
        path = os.path.join(state_dir, name)
        src, raw, empty_corrupt = lossy_list(home, path, label, anoms)
        if empty_corrupt:
            mark_dirty(path)
        else:
            track_candidate(candidates, path)
            if src != len(raw): mark_dirty(path)
        return src, raw
    bots_path, projects_path, threads_path = (os.path.join(state_dir, n) for n in ("bots.json", "projects.json", "threads.json"))
    tasks_path, surfaces_path, schedules_path = (os.path.join(state_dir, n) for n in ("tasks.json", "surfaces.json", "schedules.json"))
    bots_raw, projects_raw, threads_raw = strict_list("bots.json"), strict_list("projects.json"), strict_list("threads.json")
    tasks_src, tasks_raw = lossy_state("tasks.json", "task")
    surfaces_src, surfaces_raw = lossy_state("surfaces.json", "surface")
    schedules_src, schedules_raw = lossy_state("schedules.json", "schedule")

    bots, bot_ids, bot_raw_by_id = [], set(), {}
    for i, b in enumerate(bots_raw):
        if not isinstance(b, dict): skip(anoms, "bot", f"#{i+1}", "记录不是 JSON 对象，已跳过", "invalid_record"); mark_dirty(bots_path); continue
        rid = b.get("id")
        if not isinstance(rid, str) or not rid: skip(anoms, "bot", f"#{i+1}", "缺少 id", "invalid"); mark_dirty(bots_path); continue
        if rid in bot_ids: skip(anoms, "bot", rid, "重复 Bot ID，保留首次出现", "invalid"); mark_dirty(bots_path); continue
        validate_ts(b, f"bot {rid}")
        validate_disabled_tool_groups(b, rid)
        bot_ids.add(rid); bot_raw_by_id[rid] = b
        bots.append({"id": rid, "is_lead": 1 if b.get("isLead") else 0, "created_ms": now_ms(b.get("createdAt")), "ord": len(bots), "body": JSON(b)})
    counts["bots"] = [len(bots_raw), len(bots)]
    projects, proj_ids = [], set()
    for i, p in enumerate(projects_raw):
        if not isinstance(p, dict): skip(anoms, "project", f"#{i+1}", "记录不是 JSON 对象，已跳过", "invalid_record"); mark_dirty(projects_path); continue
        rid = p.get("id")
        if not isinstance(rid, str) or not rid: skip(anoms, "project", f"#{i+1}", "缺少 id", "invalid"); mark_dirty(projects_path); continue
        if rid in proj_ids: skip(anoms, "project", rid, "重复项目 ID，保留首次出现", "invalid"); mark_dirty(projects_path); continue
        validate_ts(p, f"project {rid}")
        proj_ids.add(rid); projects.append({"id": rid, "ord": len(projects), "body": JSON(p)})
    counts["projects"] = [len(projects_raw), len(projects)]
    threads_all, seen_thread_ids = [], set()
    for i, t in enumerate(threads_raw):
        if not isinstance(t, dict): skip(anoms, "thread", f"#{i+1}", "记录不是 JSON 对象，已跳过", "invalid_record"); mark_dirty(threads_path); continue
        rid = t.get("id")
        if not isinstance(rid, str) or not rid: skip(anoms, "thread", f"#{i+1}", "缺少 id", "invalid"); mark_dirty(threads_path); continue
        if rid in seen_thread_ids: skip(anoms, "thread", rid, "重复话题 ID，保留首次出现", "invalid"); mark_dirty(threads_path); continue
        validate_ts(t, f"thread {rid}")
        if t.get("runDir"): safe_path(home, t.get("runDir"), f"话题 {rid} 的 RunDir")
        seen_thread_ids.add(rid)
        threads_all.append({"id": rid, "bot_id": t.get("botId") or "", "project_id": t.get("projectId") or None, "kind": t.get("kind") or "",
                            "status": t.get("status") or "open", "run_dir": t.get("runDir") or "", "body": JSON(t)})
    kept = []
    for t in threads_all:
        if t["bot_id"] not in bot_ids: skip(anoms, "thread", t["id"], f"所属 Bot {t['bot_id']} 不存在"); mark_dirty(threads_path); continue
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
        track_candidate(candidates, hp)
        data = open(hp, "rb").read()
        lines, unterminated = data.split(b"\n"), len(data) > 0 and not data.endswith(b"\n")
        for idx, raw in enumerate(lines):
            trimmed = raw.strip()
            if not trimmed: continue
            hist_records_total += 1
            is_tail = unterminated and idx == len(lines) - 1
            try: obj = json.loads(trimmed.decode("utf-8"))
            except Exception:
                anoms.append(("history_tail_dropped" if is_tail else "malformed_history_line", "history", hp, f"第 {idx+1} 行{'未换行残缺尾行已丢弃' if is_tail else '无法解析已跳过'}"))
                mark_dirty(hp); continue
            if isinstance(obj, dict) and isinstance(obj.get("task"), dict) and obj["task"].get("id"): task, surfaces_in = obj["task"], obj.get("surfaces") or []
            elif isinstance(obj, dict) and obj.get("id"): task, surfaces_in = obj, []
            else:
                anoms.append(("malformed_history_line", "history", hp, f"第 {idx+1} 行缺少 task.id 已跳过")); mark_dirty(hp); continue
            tid = str(task.get("id"))
            validate_ts(task, f"history {hp} 第 {idx+1} 行")
            if not task.get("threadId"): task["threadId"] = t["id"]; anoms.append(("history_thread_id_filled", "task", tid, f"按来源话题补齐 threadId={t['id']}"))
            if task.get("botId") not in bot_ids: skip(anoms, "task", tid, f"历史任务所属 Bot {task.get('botId')} 不存在"); mark_dirty(hp); continue
            if task.get("threadId") not in thread_ids: skip(anoms, "task", tid, f"历史任务所属话题 {task.get('threadId')} 不存在"); mark_dirty(hp); continue
            seq_counter += 1
            entry = {"task": task, "id": tid, "seq": seq_counter, "created_ms": now_ms(task.get("createdAt")), "status": task.get("status") or "", "archived": 1, "src": hp}
            if tid in hist_task_index:
                anoms.append(("duplicate_history_task", "task", tid, "同 history.jsonl 重复任务 ID，以最后出现为准"))
                mark_dirty(hp); mark_dirty(archived_tasks[hist_task_index[tid]].get("src")); archived_tasks[hist_task_index[tid]] = entry
            else: hist_task_index[tid] = len(archived_tasks); archived_tasks.append(entry)
            for sf in surfaces_in:
                archived_surface_total += 1
                if not isinstance(sf, dict) or not sf.get("id"): anoms.append(("invalid_record", "surface", f"history:{hp}", "历史卡片缺少 id，已跳过")); mark_dirty(hp); continue
                validate_ts(sf, f"history surface {sf['id']}")
                sid = str(sf["id"])
                if sid in surface_index:
                    anoms.append(("duplicate_archived_surface", "surface", sid, "历史卡片 ID 重复，以最后出现为准"))
                    mark_dirty(hp); mark_dirty(archived_surfaces[surface_index[sid]].get("src"))
                    archived_surfaces[surface_index[sid]].update({"surface": sf, "archived_task_id": tid, "src": hp})
                else: surface_index[sid] = len(archived_surfaces); archived_surfaces.append({"surface": sf, "archived_task_id": tid, "ord": len(archived_surfaces), "src": hp})
    counts["archived_surfaces"] = [archived_surface_total, 0]
    active_valid = []
    for item in tasks_raw:
        tid = item.get("id")
        if not isinstance(tid, str) or not tid: anoms.append(("invalid_record", "task", "", "任务缺少 ID，已跳过")); mark_dirty(tasks_path); continue
        validate_ts(item, f"task {tid}")
        active_valid.append((item, now_ms(item.get("createdAt"))))
    seen_rev, active_seq, winning = set(), {}, {}
    for i in range(len(active_valid) - 1, -1, -1):
        tid = active_valid[i][0]["id"]
        if tid in seen_rev: anoms.append(("duplicate_active_task", "task", tid, "tasks.json 重复任务 ID，以最后出现为准")); mark_dirty(tasks_path); continue
        seen_rev.add(tid); winning[tid] = i; seq_counter += 1; active_seq[tid] = seq_counter
    active_tasks, seen_active_out = [], set()
    for i, (item, cms) in enumerate(active_valid):
        tid = item["id"]; bot_id, raw_th = item.get("botId") or "", item.get("threadId") or ""
        if winning.get(tid) != i: continue
        if bot_id not in bot_ids: skip(anoms, "task", tid, f"任务所属 Bot {bot_id} 不存在"); mark_dirty(tasks_path); continue
        if raw_th and raw_th not in thread_ids: skip(anoms, "task", tid, f"任务所属话题 {raw_th} 不存在"); mark_dirty(tasks_path); continue
        if tid in hist_task_index:
            anoms.append(("active_history_task_conflict", "task", tid, "同一任务 ID 同时在 tasks.json 与 history.jsonl，以 tasks.json(archived=0) 为准"))
            mark_dirty(tasks_path); mark_dirty(archived_tasks[hist_task_index[tid]].get("src"))
        seen_active_out.add(tid)
        active_tasks.append({"task": item, "id": tid, "seq": active_seq[tid], "created_ms": cms, "status": item.get("status") or "", "bot_id": bot_id, "thread_id": raw_th or bot_id, "archived": 0})
    if seen_active_out: archived_tasks = [a for a in archived_tasks if a["id"] not in seen_active_out]
    next_task_seq = seq_counter
    counts["active_tasks"], counts["archived_tasks"] = [tasks_src, len(active_tasks)], [hist_records_total, len(archived_tasks)]
    active_map = {}
    for sf in surfaces_raw:
        sid = sf.get("id")
        if not isinstance(sid, str) or not sid: anoms.append(("invalid_record", "surface", "", "卡片缺少 ID，已跳过")); mark_dirty(surfaces_path); continue
        validate_ts(sf, f"surface {sid}")
        if sid in active_map: anoms.append(("duplicate_active_surface", "surface", sid, "surfaces.json 重复卡片 ID，以最后出现为准")); mark_dirty(surfaces_path)
        active_map[sid] = (sf, now_ms(sf.get("updatedAt")))
    active_surfaces = []
    for sid, (sf, ms) in active_map.items():
        bot_id, th = sf.get("botId") or "", sf.get("threadId") or ""
        if bot_id not in bot_ids: skip(anoms, "surface", sid, f"卡片所属 Bot {bot_id} 不存在"); mark_dirty(surfaces_path); continue
        if th and th not in thread_ids: skip(anoms, "surface", sid, f"卡片所属话题 {th} 不存在"); mark_dirty(surfaces_path); continue
        active_surfaces.append({"surface": sf, "id": sid, "ord": len(active_surfaces), "updated_ms": ms})
    filtered_archived, promoted_surfaces = [], []
    for entry in archived_surfaces:
        sid = entry["surface"]["id"]
        if sid in active_map:
            anoms.append(("surface_active_wins", "surface", sid, "活跃卡片与归档卡片 ID 冲突，以活跃卡片为准"))
            mark_dirty(surfaces_path); mark_dirty(entry.get("src")); continue
        if entry["archived_task_id"] in seen_active_out:
            sf = copy.deepcopy(entry["surface"])
            sf["taskId"] = entry["archived_task_id"]
            bot_id, th = sf.get("botId") or "", sf.get("threadId") or ""
            if bot_id not in bot_ids: skip(anoms, "surface", sid, f"原历史卡片所属 Bot {bot_id} 不存在"); mark_dirty(entry.get("src")); continue
            if th and th not in thread_ids: skip(anoms, "surface", sid, f"原历史卡片所属话题 {th} 不存在"); mark_dirty(entry.get("src")); continue
            validate_ts(sf, f"promoted surface {sid}")
            promoted_surfaces.append({"surface": sf, "id": sid, "ord": len(active_surfaces) + len(promoted_surfaces), "updated_ms": now_ms(sf.get("updatedAt"))})
            continue
        filtered_archived.append(entry)
    archived_final = []
    for entry in filtered_archived:
        sf, sid = entry["surface"], entry["surface"]["id"]
        validate_ts(sf, f"archived surface {sid}")
        bot_id, th = sf.get("botId") or "", sf.get("threadId") or ""
        if bot_id not in bot_ids: skip(anoms, "surface", sid, f"归档卡片所属 Bot {bot_id} 不存在"); mark_dirty(entry.get("src")); continue
        if th and th not in thread_ids: skip(anoms, "surface", sid, f"归档卡片所属话题 {th} 不存在"); mark_dirty(entry.get("src")); continue
        entry["ord"], entry["updated_ms"] = len(archived_final), now_ms(sf.get("updatedAt")); archived_final.append(entry)
    archived_surfaces = archived_final
    if promoted_surfaces: active_surfaces.extend(promoted_surfaces)
    promoted_count = len(promoted_surfaces)
    counts["active_surfaces"] = [surfaces_src + promoted_count, len(active_surfaces)]
    counts["archived_surfaces"] = [max(0, archived_surface_total - promoted_count), len(archived_surfaces)]
    schedules, seen_sched = [], set()
    for i, sc in enumerate(schedules_raw):
        sid = sc.get("id")
        if not isinstance(sid, str) or not sid: skip(anoms, "schedule", f"#{i+1}", "缺少 id", "invalid"); mark_dirty(schedules_path); continue
        if sid in seen_sched: skip(anoms, "schedule", sid, "重复定时任务 ID，保留首次出现", "invalid"); mark_dirty(schedules_path); continue
        validate_schedule(sc, f"schedule {sid}")
        bot_id, th = sc.get("botId") or "", sc.get("threadId") or ""
        if bot_id not in bot_ids: skip(anoms, "schedule", sid, f"定时任务所属 Bot {bot_id} 不存在"); mark_dirty(schedules_path); continue
        if th and th not in thread_ids: skip(anoms, "schedule", sid, f"定时任务所属话题 {th} 不存在"); mark_dirty(schedules_path); continue
        seen_sched.add(sid); schedules.append((sid, bot_id, th or None, now_ms(sc.get("createdAt")), len(schedules), JSON(sc)))
    counts["schedules"] = [schedules_src, len(schedules)]
    cursors_raw, cursors_initialized, cursors_source = {}, False, 0
    cp = os.path.join(state_dir, "read-cursors.json")
    if os.path.exists(cp):
        safe_path(home, cp, "read-cursors.json")
        track_candidate(candidates, cp)
        try:
            raw_c = json.loads(open(cp, "rb").read().decode("utf-8"))
            if not isinstance(raw_c, dict): raise ValueError("顶层不是对象")
            cursors_source = len(raw_c)
            for k, v in raw_c.items():
                if isinstance(v, bool) or not isinstance(v, (int, float)): raise ValueError(f"非数值游标: {k}")
                cursors_raw[k] = v
            cursors_initialized = True
        except Exception as e:
            anoms.append(("read_cursors_corrupt", "read_cursors", cp, str(e))); mark_dirty(cp); cursors_raw, cursors_initialized = {}, False
    read_cursors = {}
    for tid, secs in cursors_raw.items():
        if tid not in thread_ids: skip(anoms, "read_cursor", tid, "已读游标对应话题不存在"); mark_dirty(cp); continue
        frac, whole = math.modf(float(secs))
        us = math.floor(frac * 1_000_000 + 0.5) if frac >= 0 else math.ceil(frac * 1_000_000 - 0.5)
        read_cursors[tid] = int(whole) * 1_000_000 + us
    counts["read_cursors"] = [cursors_source, len(read_cursors)]
    asp = os.path.join(state_dir, "agent-sessions.json")
    if os.path.exists(asp):
        safe_path(home, asp, "agent-sessions.json")
        track_candidate(candidates, asp)
        try:
            raw_a = open(asp, "rb").read()
            if not raw_a.strip(): raise ValueError("JSON 文件为空（零字节或纯空白）")
            sess = json.loads(raw_a.decode("utf-8"))
            if not isinstance(sess, (dict, list)): raise ValueError("顶层类型非法")
        except Exception as e:
            anoms.append(("agent_sessions_corrupt", "agent_sessions", asp, str(e))); mark_dirty(asp)

    def is_project_key(key): return key.startswith("prj-")
    def checked_map(val, field, typ):
        if val is None: return {}
        if not isinstance(val, dict): raise ValueError(f"{field} 类型非法")
        for k, v in val.items():
            if typ == "int": ok = not isinstance(v, bool) and isinstance(v, int)
            elif typ == "bool": ok = isinstance(v, bool)
            elif typ == "str": ok = isinstance(v, str)
            else: ok = isinstance(v, dict)
            if not ok: raise ValueError(f"{field}[{k}] 类型非法")
        return val
    def merge_maps(new, old, field, key, typ):
        out, new = dict(checked_map(old or {}, field, typ)), checked_map(new or {}, field, typ)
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
        anom_start = len(anoms)
        state = {"rootTaskId": key, "coordinatorBotId": "", "lastSeq": 0, "wakeCount": 0, "circuitBroken": False, "wakeCountByTurn": {}, "circuitBrokenByTurn": {},
                 "readSeqByThread": {}, "pendingWakeByThread": {}, "pendingWakeRequesterByThread": {}, "pendingWakeTaskIdByThread": {}, "subagents": {}}
        raw_state, has_raw, sp_exists = {}, False, os.path.lexists(sp)
        sp_sig = None
        if sp_exists:
            safe_path(home, sp, "看板状态文件")
            sp_sig = file_sig(sp)
            try:
                rs = json.loads(open(sp, "rb").read().decode("utf-8"))
                if not isinstance(rs, dict): raise ValueError("顶层不是对象")
                validate_ts(rs, f"board_state {key}")
                for fld, typ in (("coordinatorBotId", str), ("lastSeq", int), ("wakeCount", int), ("circuitBroken", bool)):
                    if fld in rs and (isinstance(rs[fld], bool) != (typ is bool) or not isinstance(rs[fld], typ)): raise ValueError(f"{fld} 类型非法")
                raw_state, has_raw = rs, True
            except SystemExit: raise
            except Exception as e: anoms.append(("board_state_corrupt", "board_state", key, str(e))); raw_state, has_raw = {}, False
        st2 = copy.deepcopy(state)
        try:
            st2["coordinatorBotId"], st2["wakeCount"], st2["circuitBroken"] = raw_state.get("coordinatorBotId", "") or "", raw_state.get("wakeCount", 0) or 0, bool(raw_state.get("circuitBroken", False))
            st2["pendingWakeByThread"] = merge_maps(raw_state.get("pendingWakeByThread"), raw_state.get("pendingWakeByBot"), "pendingWakeByThread", key, "bool")
            st2["pendingWakeRequesterByThread"] = merge_maps(raw_state.get("pendingWakeRequesterByThread"), raw_state.get("pendingWakeRequesterByBot"), "pendingWakeRequesterByThread", key, "str")
            if raw_state.get("pendingWakeTaskIdByThread") is not None:
                st2["pendingWakeTaskIdByThread"] = copy.deepcopy(checked_map(raw_state.get("pendingWakeTaskIdByThread"), "pendingWakeTaskIdByThread", "str"))
            if raw_state.get("subagents") is not None:
                st2["subagents"] = copy.deepcopy(checked_map(raw_state.get("subagents"), "subagents", "dict"))
            for fld, typ in (("wakeCountByTurn", "int"), ("circuitBrokenByTurn", "bool")):
                val = raw_state.get(fld)
                if val is not None:
                    checked = checked_map(val, fld, typ)
                    if not is_project_key(key): st2[fld] = copy.deepcopy(checked)
            if not is_project_key(key):
                st2["readSeqByThread"] = merge_maps(raw_state.get("readSeqByThread"), raw_state.get("readSeqByBot"), "readSeqByThread", key, "int")
            elif raw_state.get("readSeqByThread") is not None:
                checked_map(raw_state.get("readSeqByThread"), "readSeqByThread", "int")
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
                validate_ts(entry, f"board {key} 第 {idx+1} 行")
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
        if sp_sig is not None and len(anoms) == anom_start: candidates[os.path.abspath(sp)] = sp_sig
        boards.append({"key": key, "state": state, "entries": entries, "lines": kept_lines}); board_events_total += len(entries)
    counts["boards"], counts["board_events"] = [len(board_dirs), len(boards)], [board_event_candidates, board_events_total]
    for cat, ent, rid, detail in anoms: print(f"[anomaly] {cat} {ent}/{rid}: {detail}", file=sys.stderr)
    if args.strict:
        blocking = [a for a in anoms if a[0] not in BENIGN_ANOMS]
        if blocking: raise SystemExit(f"--strict 模式下存在坏记录/非法时间戳/孤儿/冲突，已中止迁移（共 {len(blocking)} 条异常）")
    allowed_cleanup = cleanup_whitelist(home, state_dir, bot_raw_by_id, thread_ids, board_dirs)
    managed = {p: sig for p, sig in candidates.items() if p in allowed_cleanup and p not in dirty and not has_symlink_component(home, p)}
    ts = time.strftime("%Y%m%d-%H%M%S"); backup, suffix = home.rstrip("/") + f".pre-sqlite-{ts}", 1
    while os.path.exists(backup): backup, suffix = home.rstrip("/") + f".pre-sqlite-{ts}-{suffix}", suffix + 1
    subprocess.run(["cp", "-c", "-R", home, backup] if sys.platform == "darwin" else ["cp", "-a", home, backup], check=True); print(f"backup: {backup}")
    def remove_tmp():
        for sfx in ("", "-wal", "-shm", "-journal"):
            if os.path.exists(tmp_path + sfx): os.unlink(tmp_path + sfx)
    remove_tmp()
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
        if conn.execute("SELECT COUNT(*) FROM surfaces s JOIN tasks t ON t.id=s.archived_task_id WHERE s.archived=1 AND t.archived=0").fetchone()[0]:
            raise SystemExit("自检失败：存在 archived=1 指向活跃任务的卡片")
    finally: conn.close()
    os.chmod(tmp_path, 0o600); fd = os.open(tmp_path, os.O_RDONLY)
    try: os.fsync(fd)
    finally: os.close(fd)
    proc = subprocess.run([verify_bin, "store-check", "--db", tmp_path], capture_output=True, text=True)
    if proc.returncode != 0:
        remove_tmp(); raise SystemExit(f"Go 全表解码核验失败，已中止切换：{(proc.stderr or proc.stdout).strip()}")
    print(proc.stdout.strip())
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
        removed, skipped = 0, 0
        for p, sig in sorted(managed.items()):
            if p not in allowed_cleanup or has_symlink_component(home, p):
                skipped += 1; continue
            try: st = os.lstat(p)
            except FileNotFoundError: continue
            if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode) or (st.st_mtime_ns, st.st_size) != sig:
                print(f"[cleanup] 跳过已变化或非普通文件: {p}", file=sys.stderr); skipped += 1; continue
            os.unlink(p); removed += 1
        print(f"cleanup: removed {removed} managed legacy files" + (f" skipped {skipped}" if skipped else ""))
    print("migration ok"); os.close(lock_fd)
if __name__ == "__main__": main()
