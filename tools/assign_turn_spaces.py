#!/usr/bin/env python3
"""把轮次按内容归进房间（spaces），维护 space_turns 归属表。

为什么：spaces 现在只有几个目录型空间（人建的目录），会话轮次没有任何归属，
IS 的"房间"这一层是空的——素材齐（摘要、关键词）却没有一张窄表把它们挂到
房间上。

判据是**内容归属**，不是来源、不是 agent：谁写的不重要，写的是什么才决定
进哪个房间。房间分轴（project / nature / fallback），**每轮每轴最多一个房间**：
一轮可以同时属于某个项目（项目轴）和某种性质（性质轴），但不能在同一轴里挂
两个。这是"平铺 + 轴"，不是文件系统那种单路径嵌套。

每一轴单独打分：该轴的判别词命中最多者胜；本轮在该轴没命中，就继承同会话在
该轴的多数（标 inherit）；两条轴都没结果，落「其他」。

房间 = space。目录型空间（人在外部建好的）同样是房间，可以接轮次；本脚本
只新建会话型房间，不碰已有空间。

目录型房间的判据**不写死在这里**：客户名进开源仓就是泄露，而且每加一个目录
就得改代码。改成从库里读 ``spaces.kind='directory' AND axis IS NOT NULL``
——人在外部建好目录、并在库里给它标了轴，它才参与判别；标了轴的那一行标题
去掉序号前缀和扩展名就是它的判别词。没标轴的目录（例如存放资料的目录）不
参与，否则「资料」「文档」这类通用词会把半个库吸进去。

    python3 tools/assign_turn_spaces.py --dry-run   # 只打印分布
    python3 tools/assign_turn_spaces.py             # 落表

可重复跑：每次按当前判据重写这些轮的归属（先清空该轮的行），不动其他表。
"""

import os
import re
import sqlite3
import sys
from datetime import datetime, timezone

DB = os.path.expanduser("~/.vericarry/vericarry.sqlite3")

# Session rooms: (space_id, title, axis, discriminator regex). Only distinctive terms; skip
# words like "fix"/"build" that every store already has, or every room gets hit.
# Only the product's own axes here; customer/project directory names come from the store.
ROOMS = [
    ("space-room-vericarry", "VeriCarry", "project",
     r"vericarry|SettingsView|HTTPServer|McpClient|chat_round"),
    ("space-room-local-inference", "本地推理", "nature",
     r"NativeMLX|^MLX$|mlx-swift|GGUF|llama|量化|显存|KVCache|^KV$|MoE|^MTP$"),
    ("space-room-is", "信息空间", "nature",
     r"信息空间|拓扑|结算|is_objects|turn_digests|检索"),
]
# Directory rooms: besides the title discriminator, add generic business words. Words, not identity —
# they hold for any project, so they stay in code.
DIRECTORY_BUSINESS_WORDS = r"合同|招标|考核|造价"
OTHER = ("space-room-other", "其他", "fallback")


def directory_rules(con):
    """目录型房间的判据：标题去序号前缀/扩展名 + 通用业务词。"""
    rules = []
    for sid, title, axis in con.execute(
            "SELECT space_id, title, axis FROM spaces"
            " WHERE kind='directory' AND axis IS NOT NULL"):
        core = re.sub(r"^\s*\d+\s*[.、．_\-]\s*", "", title or "").strip()
        core = re.sub(r"\.[A-Za-z0-9]{1,5}$", "", core).strip()
        pat = "|".join(p for p in (re.escape(core) if core else "", DIRECTORY_BUSINESS_WORDS) if p)
        rules.append((sid, title, axis, pat))
    return rules

# A session needs this many discriminator hits to be the default room for unmatched turns.
# Too low: a 201-turn session hits "info space" once and all 201 turns go there.
MAJORITY_MIN_HITS = 3
# And at least 10% of the session turns. Otherwise 17 VeriCarry hits in 475 turns (3.6%)
# send all 475 turns there — a passing mention is not content ownership.
MAJORITY_MIN_SHARE = 0.10


def now():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


_RANK = {"content": 3, "other": 2, "inherit": 1}


def dedup(per_axis):
    """同一轮两条轴落到同一个房间时只留一行；来源取最硬的那个。

    合并过的房间会同时占两条轴（目标自己那条 + 别名那条），不去重就会
    在报表里多算一行。
    """
    out = {}
    for room, by in per_axis.values():
        if _RANK.get(by, 0) > _RANK.get(out.get(room, ""), 0):
            out[room] = by
    return out


def resolve_space(con, sid, title, axis):
    """按标题复用已有空间（目录型也算房间），没有才新建。返回 space_id。"""
    if sid:
        row = con.execute("SELECT space_id FROM spaces WHERE space_id=?", (sid,)).fetchone()
        if row:
            con.execute("UPDATE spaces SET axis=COALESCE(axis,?) WHERE space_id=?", (axis, sid))
            return row[0]
    row = con.execute("SELECT space_id FROM spaces WHERE title=?", (title,)).fetchone()
    if row:
        con.execute("UPDATE spaces SET axis=COALESCE(axis,?) WHERE space_id=?", (axis, row[0]))
        return row[0]
    con.execute(
        "INSERT INTO spaces(space_id,title,title_source,kind,parent_space_id,created_at,axis)"
        " VALUES(?,?,'content','session',NULL,?,?)",
        (sid or f"space-room-{title}", title, now(), axis))
    return sid or f"space-room-{title}"


def main():
    dry = "--dry-run" in sys.argv
    con = sqlite3.connect(DB, timeout=30)
    con.execute("PRAGMA journal_mode=WAL")

    con.execute("""CREATE TABLE IF NOT EXISTS space_turns(
        session_id TEXT NOT NULL,
        turn_index INTEGER NOT NULL,
        space_id TEXT NOT NULL REFERENCES spaces(space_id),
        assigned_by TEXT NOT NULL,
        assigned_at TEXT NOT NULL,
        PRIMARY KEY(session_id, turn_index, space_id))""")
    con.execute("CREATE INDEX IF NOT EXISTS idx_space_turns_space"
                " ON space_turns(space_id, session_id, turn_index)")
    # Merged rooms: keep the source criteria under the target, or the source room returns.
    con.execute("""CREATE TABLE IF NOT EXISTS space_room_aliases(
        source_id TEXT PRIMARY KEY,
        target_space_id TEXT NOT NULL,
        axis TEXT NOT NULL,
        pattern TEXT NOT NULL,
        merged_at TEXT NOT NULL)""")
    merged = {row[0] for row in con.execute(
        "SELECT source_id FROM space_room_aliases")}
    alias_rules = {}
    for target, title, axis, pat in con.execute(
            "SELECT a.target_space_id, s.title, a.axis, a.pattern"
            " FROM space_room_aliases a JOIN spaces s ON s.space_id=a.target_space_id"):
        alias_rules.setdefault((target, axis, title), []).append(pat)
    all_rooms = [r for r in ROOMS + directory_rules(con) if r[0] not in merged]
    for (target, axis, title), pats in alias_rules.items():
        all_rooms.append(
            (target, title, axis, "|".join(f"({p})" for p in pats)))
    rules = [(sid or title, title, axis, re.compile(pat, re.I))
             for sid, title, axis, pat in all_rooms]
    kw = {}
    for s, t, term in con.execute(
            "SELECT tk.session_id, tk.turn_index, k.term FROM turn_keywords tk"
            " JOIN keywords k USING(keyword_id)"):
        kw.setdefault((s, t), []).append(term)

    turns = [r for r in con.execute(
        "SELECT session_id, turn_index FROM turn_digests ORDER BY session_id, turn_index")]

    chosen, hits = {}, 0
    for key in turns:
        terms = kw.get(key, [])
        per_axis = {}
        for sid, title, axis, rx in rules:
            n = sum(1 for x in terms if rx.search(x))
            if n > per_axis.get(axis, (0, None))[0]:
                per_axis[axis] = (n, sid)
        got = {axis: sid for axis, (n, sid) in per_axis.items() if n > 0}
        if got:
            chosen[key] = {axis: (sid, "content") for axis, sid in got.items()}
            hits += 1

    # Session majority (per axis), inherited by turns with no hit on that axis
    from collections import Counter
    maj = {}
    for (s, _t), per_axis in chosen.items():
        for axis, (room, _) in per_axis.items():
            maj.setdefault((s, axis), Counter())[room] += 1
    turns_per_session = Counter(s for s, _ in turns)
    maj = {k: c.most_common(1)[0][0] for k, c in maj.items()
           if c.most_common(1)[0][1] >= MAJORITY_MIN_HITS
           and c.most_common(1)[0][1] >= MAJORITY_MIN_SHARE * turns_per_session[k[0]]}

    for key in turns:
        per_axis = chosen.setdefault(key, {})
        for axis in ("project", "nature"):
            if axis not in per_axis and (key[0], axis) in maj:
                per_axis[axis] = (maj[(key[0], axis)], "inherit")
        if not per_axis:
            per_axis["fallback"] = (OTHER[0], "other")

    if dry:
        flat = [dedup(per_axis) for per_axis in chosen.values()]
        dist = Counter(room for d in flat for room in d)
        by = Counter(v for d in flat for v in d.values())
        print(f"轮次 {len(turns)}；命中判别词 {hits}；归属行 {sum(dist.values())}；来源 {dict(by)}")
        for sid, n in dist.most_common():
            title = next((t for i, t, _a, _p in all_rooms if (i or t) == sid), OTHER[1])
            print(f"  {title:12s} {n:6d}")
        return

    ids = {sid or title: resolve_space(con, sid, title, axis)
           for sid, title, axis, _p in all_rooms}
    ids[OTHER[0]] = resolve_space(con, *OTHER)
    ts = now()
    # Turns with a digest: clear then rewrite — this pass alone decides a turn's room.
    con.execute(
        "DELETE FROM space_turns WHERE EXISTS ("
        " SELECT 1 FROM turn_digests d"
        "  WHERE d.session_id=space_turns.session_id"
        "    AND d.turn_index=space_turns.turn_index)")
    rows = [(s, t, ids[room], by, ts)
            for (s, t), per_axis in chosen.items()
            for room, by in dedup(per_axis).items()]
    con.executemany(
        "INSERT INTO space_turns(session_id,turn_index,space_id,assigned_by,assigned_at)"
        " VALUES(?,?,?,?,?) ON CONFLICT(session_id,turn_index,space_id) DO UPDATE SET"
        " assigned_by=excluded.assigned_by, assigned_at=excluded.assigned_at", rows)
    con.commit()

    dist = dict(con.execute(
        "SELECT space_id, count(*) FROM space_turns GROUP BY 1 ORDER BY 2 DESC"))
    print(f"写入 {len(rows)} 行")
    for sid, n in dist.items():
        title = con.execute("SELECT title FROM spaces WHERE space_id=?", (sid,)).fetchone()
        print(f"  {(title[0] if title else sid):12s} {n:6d}")
    con.close()


if __name__ == "__main__":
    main()
