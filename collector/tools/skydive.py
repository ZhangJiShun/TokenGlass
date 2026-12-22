"""Skydive（macOS）本机用量：只读任务库里的时间戳，统计会话时长、会话数与任务数。

独立于 token/成本账本，不存任务标题/正文/账号标识，不参加设备同步。
"""

import glob
import hashlib
import json
import math
import os
import sqlite3
import sys
import tempfile
import time
from datetime import datetime, timedelta
from pathlib import Path

from ..core import paths
from ..core.timeutil import RANGE_KEYS

TOOL = "skydive"
_TASKS_REL = ("Library", "Application Support", "com.openai.sky.dive", "Tasks")
_FUTURE_SLACK = 60.0


def _digest(value):
    return hashlib.sha256(str(value).encode("utf-8", "ignore")).hexdigest()[:24]


def _archive_path():
    return os.path.join(paths.user_dir(), "skydive_history.json")


def _databases():
    root = os.path.join(os.path.realpath(paths.home()), *_TASKS_REL)
    if not os.path.isdir(root):
        return []
    found = []
    for path in sorted(glob.glob(os.path.join(glob.escape(root), "*", "primary.sqlite3"))):
        if os.path.isfile(path) and os.path.realpath(path) == path:
            found.append(Path(path))
    return found


def _is_epoch(value, now):
    return (type(value) in (int, float) and math.isfinite(value)
            and 0 < value <= now + _FUTURE_SLACK)


def _read_db(path, now):
    """以只读快照方式读取（含 WAL），仅提取时间戳区间和任务创建时间。"""
    db = sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=0.15)
    try:
        db.execute("PRAGMA query_only=ON")
        db.execute("PRAGMA trusted_schema=OFF")
        db.execute("PRAGMA temp_store=MEMORY")
        spans = {}
        tasks = {}
        for item_id, created in db.execute("SELECT id, created FROM history_items"):
            if not isinstance(item_id, str) or not _is_epoch(created, now):
                continue
            session = item_id.split("/", 1)[0].strip()
            if not session or session.lower() == "unknown":
                continue
            key = _digest(f"{path.parent.name}:{session}")
            prev = spans.get(key)
            if prev is None:
                spans[key] = [float(created), float(created)]
            else:
                prev[0] = min(prev[0], float(created))
                prev[1] = max(prev[1], float(created))
        for task_id, record in db.execute("SELECT id, record FROM tasks"):
            if not isinstance(record, (bytes, bytearray, str)):
                continue
            try:
                payload = json.loads(record.decode("utf-8") if isinstance(record, (bytes, bytearray)) else record)
            except Exception:
                continue
            created = payload.get("created") if isinstance(payload, dict) else None
            if _is_epoch(created, now):
                tasks[_digest(f"{path.parent.name}:task:{task_id}")] = float(created)
        return spans, tasks
    finally:
        db.close()


def _load_archive(path):
    """返回 (archive, unreadable)；文件存在但不可读/损坏时 unreadable=True，绝不覆盖原文件。"""
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except FileNotFoundError:
        return {"version": 1, "spans": {}, "tasks": {}}, False
    except (OSError, ValueError):
        return {"version": 1, "spans": {}, "tasks": {}}, True
    if isinstance(data, dict) and isinstance(data.get("spans"), dict) and isinstance(data.get("tasks"), dict):
        return data, False
    return {"version": 1, "spans": {}, "tasks": {}}, True


def _save_archive(path, archive):
    directory = os.path.dirname(path)
    os.makedirs(directory, mode=0o700, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".skydive-", suffix=".json", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(archive, handle, ensure_ascii=False)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def _union_spans(spans):
    merged = []
    for start, end in sorted(spans):
        if merged and start <= merged[-1][1]:
            merged[-1][1] = max(merged[-1][1], end)
        else:
            merged.append([start, end])
    return merged


def _totals(spans, task_times, start, end):
    """区间内裁剪跨午夜会话；并发会话分开计数，但经过时长按并集算一次。"""
    clipped = [(max(a, start), min(b, end)) for a, b in spans
               if a < end and (b > start or a == b == start)]
    seconds = sum(b - a for a, b in _union_spans(clipped))
    return {"sessions": len(clipped), "seconds": round(seconds, 3),
            "tasks": sum(start <= created < end for created in task_times)}


def scan(book, ranges, cache_dir=None, now=None):
    del book, cache_dir
    if sys.platform != "darwin":
        return {"available": False}
    stamp = float(time.time() if now is None else now)
    archive_path = _archive_path()
    archive, unreadable = _load_archive(archive_path)
    dbs = _databases()
    if not dbs and not archive["spans"] and not archive["tasks"]:
        return {"available": False, "partial": True} if unreadable else {"available": False}

    partial = unreadable
    dirty = False
    for db_path in dbs:
        try:
            spans, tasks = _read_db(db_path, stamp)
        except (OSError, sqlite3.Error):
            partial = True
            continue
        for key, span in spans.items():
            prev = archive["spans"].get(key)
            if prev is None:
                archive["spans"][key] = span
                dirty = True
            else:
                merged = [min(prev[0], span[0]), max(prev[1], span[1])]
                if merged != prev:
                    archive["spans"][key] = merged
                    dirty = True
        for key, created in tasks.items():
            if archive["tasks"].get(key) != created:
                archive["tasks"][key] = created
                dirty = True

    if dirty and not unreadable:
        try:
            _save_archive(archive_path, archive)
        except OSError:
            partial = True

    spans = [(float(s[0]), float(s[1])) for s in archive["spans"].values()
             if isinstance(s, list) and len(s) == 2
             and all(type(v) in (int, float) and math.isfinite(v) for v in s)]
    task_times = [float(t) for t in archive["tasks"].values()
                  if type(t) in (int, float) and math.isfinite(t)]
    if not spans and not task_times:
        return {"available": False, "partial": True} if partial else {"available": False}

    next_month = (ranges.month.replace(day=28) + timedelta(days=4)).replace(day=1)
    next_year = ranges.year.replace(year=ranges.year.year + 1)

    def day_ts(day):
        return datetime(day.year, day.month, day.day).astimezone().timestamp()

    bounds = {
        "today": (day_ts(ranges.today), day_ts(ranges.today + timedelta(days=1))),
        "yesterday": (day_ts(ranges.yesterday), day_ts(ranges.today)),
        "week": (day_ts(ranges.week), day_ts(ranges.week + timedelta(days=7))),
        "last_week": (day_ts(ranges.last_week), day_ts(ranges.week)),
        "month": (day_ts(ranges.month), day_ts(next_month)),
        "year": (day_ts(ranges.year), day_ts(next_year)),
        "all": (float("-inf"), float("inf")),
    }
    formatted = {key: _totals(spans, task_times, lo, hi) for key, (lo, hi) in bounds.items()}
    result = {"available": True, "ranges": formatted}
    if partial:
        result["partial"] = True
    return result
