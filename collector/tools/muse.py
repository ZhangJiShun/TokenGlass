"""Muse 桌面版（macOS）用量：只读本机主聊天缓存里的 `[usage]` 尾行与客户端计时，仅保存在本机。

与命令行版 Muse Code（musecode.py）完全分开。不存聊天正文，不参加设备同步。
"""

import hashlib
import json
import os
import re
import sqlite3
import sys
from datetime import datetime, timedelta, timezone

from ..core import paths, perf
from ..core.timeutil import RANGE_KEYS, parse_timestamp

TOOL = "muse"
MAX_FILE_BYTES = 16 * 1024 * 1024
_CACHE_REL = ("Library", "Caches", "com.meta.endo", "HatchEmbedDurableCache", "chat-main-transcript.json")
_USAGE_LINE = re.compile(
    r"\[usage\]\s+[^\n]*?context_tokens=(\d+)\s+[^\n]*?response_tokens=(\d+)[^\n]*?source=provider\b",
    re.IGNORECASE,
)
_USAGE_LINE_ALT = re.compile(
    r"\[usage\][^\n]*\bsource=provider\b[^\n]*",
    re.IGNORECASE,
)
_KV_INT = re.compile(r"\b(context_tokens|response_tokens|total_input_tokens|total_output_tokens)=(\d+)\b")
_USAGE_ACK = re.compile(r"Usage\s+mode:\s*[\u2066-\u2069\s]*(on|off)\b", re.IGNORECASE)
_STATUS_USAGE = re.compile(r"\busage=(on|off)\b", re.IGNORECASE)
_MAX_TOKENS = 100_000_000


def _digest(value):
    return hashlib.sha256(str(value).encode("utf-8", "ignore")).hexdigest()


def _source_path():
    return os.path.join(os.path.realpath(paths.home()), *_CACHE_REL)


def _archive_path():
    return os.path.join(paths.user_dir(), "muse_history.sqlite3")


def _enabled():
    try:
        with open(os.path.join(paths.user_dir(), "config.json"), encoding="utf-8") as handle:
            data = json.load(handle)
        return isinstance(data, dict) and data.get("muse_enabled") is True
    except (OSError, ValueError):
        return False


def _read_snapshot():
    path = _source_path()
    try:
        if not os.path.isfile(path) or os.path.realpath(path) != path:
            return None
        if os.path.getsize(path) > MAX_FILE_BYTES:
            return None
        with open(path, "rb") as handle:
            raw = handle.read(MAX_FILE_BYTES + 1)
        if len(raw) > MAX_FILE_BYTES:
            return None
        data = json.loads(raw.decode("utf-8", "strict"))
        if isinstance(data, dict) and isinstance(data.get("messagesById"), dict):
            return data
    except (OSError, ValueError, RuntimeError):
        return None
    return None


def _timing_ms(message, output_tokens):
    """提取客户端首字延迟（ms）和流式接收时长（ms）；明显缓冲或异常值剔除。"""
    analytics = message.get("analytics")
    if not isinstance(analytics, dict):
        return None, None

    def diff(end_key, start_key):
        end, start = analytics.get(end_key), analytics.get(start_key)
        if type(end) is int and type(start) is int and 0 < start <= end < 10**14:
            return end - start
        return None

    ttft = diff("firstTokenAtMs", "requestSentAtMs")
    if ttft is not None and not (0 < ttft <= 10 * 60 * 1000):
        ttft = None
    span = diff("lastTokenAtMs", "firstTokenAtMs")
    if span is not None and not perf.add_sample({}, "Muse", output_tokens, span / 1000.0):
        span = None
    return ttft, span


def _parse_reply_usage(content):
    """只解析回复末尾带 source=provider 的机器行，返回 (input, output) 或 None。"""
    if not isinstance(content, str) or "[usage]" not in content or "source=provider" not in content:
        return None
    tail = content.rstrip().splitlines()[-1] if content.strip() else ""
    if not _USAGE_LINE_ALT.search(tail):
        return None
    values = {k: int(v) for k, v in _KV_INT.findall(tail)}
    inp, out = values.get("context_tokens"), values.get("response_tokens")
    if inp is None or out is None or not (0 <= inp <= _MAX_TOKENS and 0 <= out <= _MAX_TOKENS):
        return None
    return inp, out


def _parse_status_snapshot(content):
    if not isinstance(content, str):
        return None, None
    values = {k: int(v) for k, v in _KV_INT.findall(content)}
    total = None
    if "total_input_tokens" in values or "total_output_tokens" in values:
        total = values.get("total_input_tokens", 0) + values.get("total_output_tokens", 0)
    mode_match = _STATUS_USAGE.search(content)
    mode = mode_match.group(1).lower() if mode_match else None
    return total, mode


def _epoch(value):
    if not isinstance(value, str):
        return None
    moment = parse_timestamp(value)
    return moment.timestamp() if moment is not None else None


def _extract_events(snapshot):
    """从快照提取 (scope_hash, events, state_updates, status_snapshot)。"""
    raw_scope = snapshot.get("sourceKey") or snapshot.get("cacheKey") or "default"
    scope = _digest(raw_scope)
    messages = snapshot["messagesById"]
    events = {}
    mode_changes = []   # (epoch, is_off)
    latest_status = None

    for msg_id, msg in messages.items():
        if not isinstance(msg, dict):
            continue
        role = msg.get("role")
        content = msg.get("content")
        created = msg.get("createdAt")
        stamp = _epoch(created)
        if role != "assistant" or stamp is None or not isinstance(content, str):
            continue
        if msg.get("isTextStreaming") is True:
            continue

        reply_to = msg.get("replyToMessageId")
        parent = messages.get(reply_to) if isinstance(reply_to, str) else None
        parent_text = (parent.get("content") or "").strip().lower() if isinstance(parent, dict) else ""

        if parent_text in ("/usage on", "/usage off"):
            ack = _USAGE_ACK.search(content)
            if ack:
                mode_changes.append((stamp, ack.group(1).lower() == "off"))
            continue

        if parent_text == "/status":
            snap_total, status_mode = _parse_status_snapshot(content)
            if status_mode is not None:
                mode_changes.append((stamp, status_mode == "off"))
            if snap_total is not None and (latest_status is None or stamp >= latest_status[0]):
                latest_status = (stamp, snap_total, created)
            continue

        parsed = _parse_reply_usage(content)
        if parsed is None:
            continue
        inp, out = parsed
        ttft_ms, span_ms = _timing_ms(msg, out)
        events[_digest(msg.get("messageId") or msg_id)] = (stamp, inp, out, ttft_ms, span_ms)
        mode_changes.append((stamp, False))

    latest_mode = None
    if mode_changes:
        mode_changes.sort(key=lambda item: item[0])
        latest_mode = (mode_changes[-1][0], mode_changes[-1][1])
    return scope, events, latest_mode, latest_status


def _open_archive(path):
    if os.path.islink(path):
        raise OSError("refusing symlink archive")
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    # 原子以 0o600 创建并拒跟软链，避免出现 0o644 权限窗口。
    fd = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    os.close(fd)
    db = sqlite3.connect(path, timeout=1.0)
    db.execute("CREATE TABLE IF NOT EXISTS events ("
               "scope TEXT NOT NULL, id TEXT NOT NULL, ts REAL NOT NULL, "
               "inp INTEGER NOT NULL, out INTEGER NOT NULL, ttft_ms INTEGER, span_ms INTEGER, "
               "PRIMARY KEY (scope, id))")
    db.execute("CREATE TABLE IF NOT EXISTS scope_state ("
               "scope TEXT PRIMARY KEY, mode_ts REAL, usage_off INTEGER, "
               "snap_ts REAL, snap_total INTEGER, snap_time TEXT)")
    return db


def _median(values):
    if not values:
        return None
    ordered = sorted(values)
    mid = len(ordered) // 2
    if len(ordered) % 2 == 1:
        return ordered[mid]
    return round((ordered[mid - 1] + ordered[mid]) / 2, 1)


def _range_bounds(ranges):
    def day_ts(day):
        return datetime(day.year, day.month, day.day).astimezone().timestamp()

    next_month = (ranges.month.replace(day=28) + timedelta(days=4)).replace(day=1)
    next_year = ranges.year.replace(year=ranges.year.year + 1)
    return {
        "today": (day_ts(ranges.today), day_ts(ranges.today + timedelta(days=1))),
        "yesterday": (day_ts(ranges.yesterday), day_ts(ranges.today)),
        "week": (day_ts(ranges.week), day_ts(ranges.week + timedelta(days=7))),
        "last_week": (day_ts(ranges.last_week), day_ts(ranges.week)),
        "month": (day_ts(ranges.month), day_ts(next_month)),
        "year": (day_ts(ranges.year), day_ts(next_year)),
        "all": (float("-inf"), float("inf")),
    }


def _summarize(rows, ranges):
    bounds = _range_bounds(ranges)
    buckets = {key: {"input": 0, "output": 0, "count": 0, "ttfts": [], "perf_out": 0, "perf_ms": 0}
               for key in RANGE_KEYS}
    for ts, inp, out, ttft_ms, span_ms in rows:
        for key, (lo, hi) in bounds.items():
            if lo <= ts < hi:
                b = buckets[key]
                b["input"] += inp
                b["output"] += out
                b["count"] += 1
                if ttft_ms is not None:
                    b["ttfts"].append(ttft_ms)
                if span_ms is not None and span_ms > 0:
                    b["perf_out"] += out
                    b["perf_ms"] += span_ms
    formatted = {}
    for key, b in buckets.items():
        tps = round(b["perf_out"] / (b["perf_ms"] / 1000.0), 1) if b["perf_ms"] > 0 else None
        entry = {"input": b["input"], "output": b["output"], "count": b["count"],
                 "tps": tps, "ttft_ms": _median(b["ttfts"])}
        formatted[key] = entry
    return formatted


def scan(book, ranges, cache_dir=None):
    del book, cache_dir
    if sys.platform != "darwin" or not _enabled():
        return {"available": False, "enabled": False}
    snapshot = _read_snapshot()
    archive = _archive_path()
    scope = None
    events = {}
    latest_mode = None
    latest_status = None
    if snapshot is not None:
        scope, events, latest_mode, latest_status = _extract_events(snapshot)
    elif not os.path.isfile(archive):
        return {"available": False, "enabled": True}

    try:
        db = _open_archive(archive)
    except (OSError, sqlite3.Error):
        return {"available": False, "enabled": True}
    try:
        if scope is not None:
            for eid, (ts, inp, out, ttft_ms, span_ms) in events.items():
                db.execute("INSERT OR IGNORE INTO events(scope, id, ts, inp, out, ttft_ms, span_ms) "
                           "VALUES(?,?,?,?,?,?,?)", (scope, eid, ts, inp, out, ttft_ms, span_ms))
            row = db.execute("SELECT mode_ts, usage_off, snap_ts, snap_total, snap_time "
                             "FROM scope_state WHERE scope = ?", (scope,)).fetchone()
            mode_ts, usage_off, snap_ts, snap_total, snap_time = row if row else (None, None, None, None, None)
            if latest_mode is not None and (mode_ts is None or latest_mode[0] >= mode_ts):
                mode_ts, usage_off = latest_mode[0], int(latest_mode[1])
            if latest_status is not None and (snap_ts is None or latest_status[0] >= snap_ts):
                snap_ts, snap_total, snap_time = latest_status
            db.execute("INSERT INTO scope_state(scope, mode_ts, usage_off, snap_ts, snap_total, snap_time) "
                       "VALUES(?,?,?,?,?,?) "
                       "ON CONFLICT(scope) DO UPDATE SET mode_ts=excluded.mode_ts, usage_off=excluded.usage_off, "
                       "snap_ts=excluded.snap_ts, snap_total=excluded.snap_total, snap_time=excluded.snap_time",
                       (scope, mode_ts, usage_off, snap_ts, snap_total, snap_time))
            db.commit()
            rows = db.execute("SELECT ts, inp, out, ttft_ms, span_ms FROM events WHERE scope = ?",
                              (scope,)).fetchall()
        else:
            # 源快照缺失时只读最近活跃的单个 scope，不把不同账号数据混在一起。
            latest_row = db.execute(
                "SELECT scope, usage_off, snap_total, snap_time FROM scope_state "
                "ORDER BY COALESCE(mode_ts, snap_ts, 0) DESC LIMIT 1"
            ).fetchone()
            if latest_row:
                active_scope, usage_off, snap_total, snap_time = latest_row
                rows = db.execute("SELECT ts, inp, out, ttft_ms, span_ms FROM events WHERE scope = ?",
                                  (active_scope,)).fetchall()
            else:
                rows = []
                usage_off = snap_total = snap_time = None
    except sqlite3.Error:
        return {"available": False, "enabled": True}
    finally:
        db.close()

    result = {"available": True, "enabled": True, "ranges": _summarize(rows, ranges)}
    if usage_off is not None:
        result["usage_off"] = bool(usage_off)
    if snap_total is not None:
        result["snapshot_total"] = int(snap_total)
        result["snapshot_time"] = snap_time
    return result
