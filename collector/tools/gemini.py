"""Gemini CLI 与 Antigravity 的用量：按天、按模型汇总 token 和成本。

口径见 docs/collector-spec/gemini.md。两类来源：
- Gemini CLI 的会话文件（session-*.json 整份快照、*.jsonl 追加式变更日志），助手消息带 tokens；
- Antigravity 的会话库 conversations/<id>.db，gen_metadata 表里每次生成一条 protobuf 记录。
同一会话可能有多份文件（快照、变更日志、会话库），只取最完整的一份。
"""

import hashlib
import json
import os
from datetime import datetime, timezone

from ..core import ledger, memo, paths, perf
from ..core.cache import ToolCache
from ..core.models import display_name
from ..core.pricing import _effort_aliases
from ..core import price_data
from ..core.timeutil import RANGE_KEYS, parse_timestamp, usage_local_day_hour
from . import _shared

TOOL = "gemini"
RULES_VERSION = 2   # 2：按响应 ID 跨分叉去重、读取检查点/重试用量

# Tokei 自动唤醒 Antigravity 时用的工作目录名；agy 会把它写进会话库，认出来的会话不算用量。
# 必须与 Swift `AntigravityWake.workDirectoryName` 一致。
WAKE_DIR_NAME = "tokei-agy-wake"
_MAX_TOKENS = 100_000_000          # 单次生成超过这个数，是记录解错位了
_MIN_EPOCH = 1_577_836_800         # 2020-01-01，更早的时间必然是解错位
_MAX_EPOCH = 1 << 34
_VARINT_BYTES = 10                 # 64 位整数最多 10 个字节
_MAX_PROTO_FIELDS = 4096
_MAX_RESPONSE_ID_LEN = 128
_CHECKPOINT_STEP_TYPE = 23         # CORTEX_STEP_TYPE_CHECKPOINT（普通 step 15 是 gen_metadata 镜像）
_EFFORT = _effort_aliases()
_ROLE_MODELS = price_data.ANTIGRAVITY_ROLE_MODELS
# 价格按 Antigravity 角色核实过的模型；这些模型的不同写法合成一行
_ANTIGRAVITY_MODELS = frozenset(("google/gemini-helium", *_ROLE_MODELS.values(), *_EFFORT.values()))
_FIELDS = ("in", "out", "cached", "thoughts")
# 逐日记录里的口径版本：账本按它判断新记录能否替换旧记录（改了解析口径就升版本）
LEDGER_VERSION = 4
ROLE_PRICING_VERSION = 2


# ---------------------------------------------------------------- 找文件

def _learned_dirs():
    """采集器从运行中的 `agy --gemini-dir X` 学到的会话目录（App 那边写进 ~/.tokei/antigravity_dirs.json）。"""
    data = _shared.read_json(os.path.join(paths.user_dir(), "antigravity_dirs.json"), {})
    dirs = data.get("dirs") if isinstance(data, dict) else None
    return [d for d in dirs if isinstance(d, str) and os.path.isabs(d)] if isinstance(dirs, list) else []


def _profile_dirs(profiles, *subdirs):
    """<profiles>/<profile>/<subdirs...>/conversations（跳过点开头和指向目录外的软链）。"""
    if not os.path.isdir(profiles):
        return []
    real_root = os.path.realpath(profiles)
    try:
        names = sorted(os.listdir(real_root))
    except OSError:
        return []
    found = []
    for name in names:
        if name.startswith("."):
            continue
        conversations = os.path.join(real_root, name, *subdirs, "conversations")
        real_conv = os.path.realpath(conversations)
        if os.path.normcase(real_conv) == os.path.normcase(conversations):
            found.append(real_conv)
    return found


def roots():
    home = paths.home()
    gemini = os.path.join(home, ".gemini")
    t3_profiles = os.path.join(home, ".t3", "userdata", "providers", "antigravity")
    orca_profiles = os.path.join(home, "Library", "Application Support", "orca", "agy-sessions")
    extra = [os.environ["TOKEI_ANTIGRAVITY_DIR"]] if "TOKEI_ANTIGRAVITY_DIR" in os.environ else []
    return paths.candidates(
        "TOKEI_GEMINI_DIR",
        os.path.join(gemini, "tmp"),
        os.path.join(gemini, "antigravity-cli", "conversations"),
        os.path.join(gemini, "antigravity", "conversations"),
        os.path.join(gemini, "antigravity-ide", "conversations"),
        os.path.join(gemini, "gemini-cli", "conversations"),
        *_profile_dirs(t3_profiles, "antigravity-acp"),
        *_profile_dirs(orca_profiles),
        *extra, *_learned_dirs())


def _wanted(root, directory, name):
    if name.endswith(".db"):
        return not name.endswith("conversation_summaries.db")
    if name.startswith("session-") and name.endswith((".json", ".jsonl")):
        return True
    if not name.endswith(".jsonl"):
        return False
    # <root>/<项目>/chats/ 下面任意深度的 .jsonl（子代理会话放在以父会话命名的子目录里）
    parts = os.path.relpath(directory, root).split(os.sep)
    return len(parts) >= 2 and parts[1] == "chats"


def session_files(dirs=None):
    """会话文件的真实路径，排好序。跳过 . 开头的文件和目录。"""
    found = set()
    for root in (dirs if dirs is not None else roots()):
        if not os.path.isdir(root):
            continue
        visited = set()
        for directory, subdirs, names in os.walk(root, followlinks=True):
            real = os.path.realpath(directory)
            if real in visited:
                subdirs[:] = []
                continue
            visited.add(real)
            subdirs[:] = [d for d in subdirs if not d.startswith(".")]
            for name in names:
                if name.startswith(".") or not _wanted(root, directory, name):
                    continue
                path = os.path.join(directory, name)
                if os.path.isfile(path):
                    found.add(os.path.realpath(path))
    return sorted(found)


# ---------------------------------------------------------------- protobuf

def _varint(data, offset):
    value = shift = 0
    for _ in range(_VARINT_BYTES):
        if offset >= len(data):
            break
        byte = data[offset]
        offset += 1
        value |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return value, offset
        shift += 7
    raise ValueError("bad varint")


def fields(data):
    """[(字段号, 线型, 值)]；大记录走 memoryview，遇到坏数据、零字段号或超出上限就安全退出。"""
    if not isinstance(data, (bytes, bytearray, memoryview)):
        return []
    view = memoryview(data) if len(data) > 65536 and not isinstance(data, memoryview) else data
    result, offset = [], 0
    while offset < len(view):
        try:
            key, offset = _varint(view, offset)
            field_number = key >> 3
            if not field_number or len(result) >= _MAX_PROTO_FIELDS:
                return []
            wire = key & 0x7
            if wire == 0:
                value, offset = _varint(view, offset)
            elif wire == 2:
                length, offset = _varint(view, offset)
                if offset + length > len(view):
                    break
                value = view[offset:offset + length]
                offset += length
            elif wire in (1, 5):
                width = 8 if wire == 1 else 4
                if offset + width > len(view):
                    break
                value = view[offset:offset + width]
                offset += width
            else:
                break
        except ValueError:
            break
        result.append((field_number, wire, value))
    return result


def _response_key(raw):
    if not isinstance(raw, (bytes, bytearray, memoryview)) or not raw or len(raw) > 4 * _MAX_RESPONSE_ID_LEN:
        return None
    try:
        text = bytes(raw).decode("utf-8")
    except UnicodeDecodeError:
        return None
    if not text or len(text) > _MAX_RESPONSE_ID_LEN or not text.isprintable() or text != text.strip():
        return None
    return hashlib.sha256(("resp:" + text).encode("utf-8")).hexdigest()[:32]


def _model_usage(data, *, allow_empty=False):
    """解 ModelUsageStats（生成记录、检查点摘要、重试记录共用）。

    → (模型枚举号或 None, {in, out, cached, thoughts}, (去重哈希元组))；不合法返回 None。"""
    counts, ids = {}, {}
    for number, wire, value in fields(data):
        if wire == 0 and number in (1, 2, 3, 5, 9, 10):
            if number != 1 and value > _MAX_TOKENS:
                return None
            counts[number] = value
        elif wire == 2 and number in (7, 11, 12):
            hashed = _response_key(value)
            if hashed:
                ids[number] = hashed
    cached = counts.get(5, 0)
    thoughts = counts.get(9, 0)
    raw_out = counts.get(3, 0)
    # 字段 4.3 已含思考；优先用显式的回复字数（字段 10）
    visible = counts.get(10, max(raw_out - thoughts, 0))
    inp = counts.get(2, 0) + cached
    if max(inp, visible, cached, thoughts) > _MAX_TOKENS:
        return None
    if not allow_empty and not (inp or visible or thoughts):
        return None
    # 字段 7（主响应 ID）放首位，与旧缓存保持兼容
    keys = tuple(ids[k] for k in (7, 11, 12) if k in ids)
    return counts.get(1), {"in": inp, "out": visible, "cached": cached, "thoughts": thoughts}, keys


def _checkpoint_usages(step_fields):
    """从检查点步骤（step_type == 23）的 metadata 中提取主用量和独立重试用量。"""
    primary = next((_model_usage(v) for f, w, v in step_fields if f == 9 and w == 2), None)
    if primary is not None:
        yield primary
    for number, wire, info in step_fields:
        if number != 28 or wire != 2:
            continue
        for sub, sub_wire, retry_data in fields(info):
            if sub != 2 or sub_wire != 2:
                continue
            retry = _model_usage(retry_data)
            if retry is None:
                continue
            if primary is None:
                primary = retry
            elif not retry[2] or (not primary[2] and retry[:2] == primary[:2]):
                continue
            yield retry


def _duration(data):
    """google.protobuf.Duration → 秒；纳秒部分不合法返回 None。"""
    seconds = nanos = 0
    for number, wire, value in fields(data):
        if wire == 0 and number == 1:
            seconds = value
        elif wire == 0 and number == 2:
            nanos = value
    return seconds + nanos / 1e9 if nanos < 1_000_000_000 else None


def _valid_epoch(value):
    return isinstance(value, int) and _MIN_EPOCH <= value <= _MAX_EPOCH


def _parse_generation(record, fallback_epoch=None):
    """一条生成记录 → (模型, 枚举号, tokens字典, 响应哈希元组, 秒级时间, timing|None)；解不出返回 None。"""
    model, enum, epoch = "unknown", None, None
    ttft = stream = None
    usage_data = None
    for number, wire, value in fields(record):
        if wire != 2:
            if number == 3 and wire == 0:
                enum = value
            continue
        if number == 11:
            ttft = _duration(value)
        elif number == 12:
            stream = _duration(value)
        elif number == 19 and len(value) <= 480:
            try:
                model = bytes(value).decode("utf-8")
            except UnicodeDecodeError:
                pass
        elif number == 4:
            usage_data = value
        elif number == 9:
            for sub, sub_wire, inner in fields(value):
                if sub == 4 and sub_wire == 2:
                    for leaf, leaf_wire, stamp in fields(inner):
                        if leaf == 1 and leaf_wire == 0:
                            epoch = stamp
    if not _valid_epoch(epoch):
        epoch = fallback_epoch
    if not _valid_epoch(epoch):
        return None
    if usage_data is None:
        return None
    parsed_usage = _model_usage(usage_data, allow_empty=True)
    if parsed_usage is None:
        return None
    usage_enum, tokens, keys = parsed_usage
    if enum is None:
        enum = usage_enum
    if not model or len(model) > 120 or not model.isprintable():
        model = "unknown"
    timing = (ttft, stream) if ttft is not None and stream is not None else None
    return model, enum, tokens, keys, epoch, timing


def generation(record, fallback_epoch=None):
    """兼容原有签名：返回 (模型, 输入不含缓存, 回复输出, 缓存读, 思考, 秒级时间, (首字秒, 流式秒)|None)。"""
    parsed = _parse_generation(record, fallback_epoch)
    if parsed is None:
        return None
    model, _enum, tokens, _keys, epoch, timing = parsed
    return model, max(tokens["in"] - tokens["cached"], 0), tokens["out"], tokens["cached"], tokens["thoughts"], epoch, timing


def _step_epoch_from_fields(step_fields):
    """steps.metadata 的字段 1 是 google.protobuf.Timestamp。"""
    for number, wire, value in step_fields:
        if number != 1 or wire != 2:
            continue
        for sub, sub_wire, stamp in fields(value):
            if sub == 1 and sub_wire == 0 and _valid_epoch(stamp):
                return stamp
    return None


def _step_epoch(metadata):
    return _step_epoch_from_fields(fields(metadata))


def _packed(data):
    values, offset = [], 0
    while offset < len(data):
        value, offset = _varint(data, offset)
        values.append(value)
    return values


def _is_wake(connection):
    try:
        rows = connection.execute("SELECT data FROM trajectory_metadata_blob").fetchall()
    except Exception:
        return False
    marker = ("/" + WAKE_DIR_NAME).encode()
    return any(isinstance(data, (bytes, bytearray)) and marker in data for (data,) in rows)


def _iso(epoch):
    return datetime.fromtimestamp(epoch, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# 读到了但没有可记的用量（自动唤醒建的库、空会话、内容不是会话快照）。和 None（这一刻读不了）分开：
# 前者是这份文件的长期状态，不影响结果复用；后者下一轮要重读
NOTHING = "nothing"


def load_database(path):
    """Antigravity 会话库 → 会话条目（含 gen_metadata 与检查点/重试步骤用量）；
    是自动唤醒、没有用量返回 NOTHING，读不了（库被锁等）返回 None。"""
    connection = None
    checkpoints = []
    step_rows = []
    rows = ()
    try:
        connection = _shared.open_sqlite(path)
        connection.execute("BEGIN")   # 两张表读同一个快照
        if _is_wake(connection):
            return NOTHING
        try:
            columns = {row[1] for row in connection.execute("PRAGMA table_info(steps)")}
        except Exception:
            columns = set()
        if columns:
            kind = "step_type" if "step_type" in columns else "NULL"
            try:
                step_rows = connection.execute(
                    f"SELECT idx, metadata, {kind} FROM steps WHERE typeof(idx)='integer' "
                    "AND typeof(metadata)='blob' AND length(metadata) BETWEEN 1 AND 1048576"
                ).fetchall()
            except Exception:
                step_rows = []
        try:
            rows = connection.execute("SELECT idx, data FROM gen_metadata ORDER BY idx ASC").fetchall()
        except Exception:
            if not step_rows:
                return None
            rows = ()
    except Exception:
        return None
    finally:
        if connection is not None:
            connection.close()

    step_epochs = {}
    for row_index, (idx, metadata, step_type) in enumerate(step_rows):
        if row_index >= 250_000:
            return None
        parsed_fields = fields(metadata)
        epoch = _step_epoch_from_fields(parsed_fields)
        if epoch is not None and isinstance(idx, int):
            step_epochs[idx] = epoch
            if step_type == _CHECKPOINT_STEP_TYPE:
                for attempt, usage in enumerate(_checkpoint_usages(parsed_fields)):
                    if len(checkpoints) >= 100_000:
                        return None
                    checkpoints.append((idx, attempt, epoch, *usage))
    name = os.path.basename(path)
    events, newest = [], ""
    model_names = {}
    seen_keys = set()
    checkpoint_keys = {key for _, _, _, _, _, keys in checkpoints for key in keys}

    for idx, data in rows:
        if not data:
            continue
        top = fields(data)
        # 字段 2 是这次生成引用的步骤号；记录自己没写时间时借步骤的时间
        steps = []
        for number, wire, value in top:
            if number == 2 and wire == 2:
                try:
                    steps.extend(_packed(value))
                except ValueError:
                    pass
        fallback = next((step_epochs[s] for s in steps if step_epochs.get(s) is not None), None)
        index = 0
        for number, wire, value in top:
            if number != 1 or wire != 2:
                continue
            try:
                parsed = _parse_generation(value, fallback)
            except Exception:   # 一条坏记录不连累同一个库里的其他记录
                parsed = None
            if parsed is None:
                continue
            model, enum, tokens, keys, epoch, timing = parsed
            if enum is not None and model != "unknown":
                model_names[enum] = model
            stamp = _iso(epoch)
            newest = max(newest, stamp)
            event = {"id": f"{name}:{idx}:{index}", "ts": stamp, "model": model,
                     "in": tokens["in"], "out": tokens["out"],
                     "cached": tokens["cached"], "thoughts": tokens["thoughts"],
                     "timing": list(timing) if timing else None}
            if keys:
                event["rkeys"] = list(keys)
                if checkpoint_keys:
                    seen_keys.update(k for k in keys if k in checkpoint_keys)
            events.append(event)
            index += 1

    # 补记检查点与独立重试用量（排除已出现在 gen_metadata 里的同响应 ID，不计入速度样本）
    for step_idx, attempt, epoch, enum, tokens, keys in checkpoints:
        if keys and any(k in seen_keys for k in keys):
            continue
        if keys:
            seen_keys.update(keys)
        model = model_names.get(enum, "unknown") if enum is not None else "unknown"
        stamp = _iso(epoch)
        newest = max(newest, stamp)
        event = {"id": f"{name}:cp:{step_idx}:{attempt}", "ts": stamp, "model": model,
                 "in": tokens["in"], "out": tokens["out"],
                 "cached": tokens["cached"], "thoughts": tokens["thoughts"],
                 "timing": None}
        if keys:
            event["rkeys"] = list(keys)
        events.append(event)

    if not events:
        return NOTHING
    return {"sid": name[:-3] if name.endswith(".db") else name, "updated": newest, "rank": 3,
            "events": events}


# ---------------------------------------------------------------- Gemini CLI 会话文件

def _apply(messages, value, replace=False):
    if replace:
        messages.clear()
    if isinstance(value, dict):
        value = [value]
    if not isinstance(value, list):
        return
    for message in value:
        if isinstance(message, dict) and message.get("id"):
            messages[str(message["id"])] = message


def _replay(handle, metadata, messages):
    """变更日志逐行重放：整条消息、$set、$push、$rewindTo（回退到某条消息之前）、会话头。"""
    for line in handle:
        try:
            record = json.loads(line)
        except ValueError:
            continue
        if not isinstance(record, dict):
            continue
        rewind = record.get("$rewindTo")
        if isinstance(rewind, str):
            if rewind in messages:
                keys = list(messages)
                for key in keys[keys.index(rewind):]:
                    del messages[key]
            else:
                messages.clear()
            continue
        if isinstance(record.get("id"), str):
            messages[record["id"]] = record
            continue
        updates = record.get("$set")
        if isinstance(updates, dict):
            if isinstance(updates.get("messages"), list):
                _apply(messages, updates["messages"], replace=True)
            metadata.update(updates)
            continue
        pushed = record.get("$push")
        if isinstance(pushed, dict):
            _apply(messages, pushed.get("messages"))
            continue
        if isinstance(record.get("sessionId"), str):
            metadata.update(record)
            _apply(messages, record.get("messages"))


def _int(value):
    try:
        return int(value or 0)
    except (TypeError, ValueError, OverflowError):
        return 0


def load_session_file(path):
    """session-*.json（整份快照）或 *.jsonl（变更日志）→ 会话条目；打不开返回 None，内容不是会话快照返回 NOTHING
    （写到一半的快照写完后修改时间和大小会变，下一轮自然重读）。"""
    metadata, messages = {}, {}
    snapshot = not path.endswith(".jsonl")
    try:
        with open(path, "r", encoding="utf-8", errors="ignore") as handle:
            if snapshot:
                try:
                    record = json.loads(handle.read())
                except ValueError:
                    return NOTHING
                if not isinstance(record, dict):
                    return NOTHING
                metadata.update(record)
                _apply(messages, record.get("messages"))
            else:
                _replay(handle, metadata, messages)
    except OSError:
        return None
    events = []
    for message_id, message in messages.items():
        tokens = message.get("tokens")
        if message.get("type") != "gemini" or not isinstance(tokens, dict) or not message.get("timestamp"):
            continue
        events.append({"id": message_id, "ts": message["timestamp"], "model": message.get("model") or "unknown",
                       "in": _int(tokens.get("input")), "out": _int(tokens.get("output")),
                       "cached": _int(tokens.get("cached")), "thoughts": _int(tokens.get("thoughts")),
                       "timing": None})
    return {"sid": metadata.get("sessionId") or os.path.basename(path),
            "updated": metadata.get("lastUpdated") or "", "rank": 1 if snapshot else 2, "events": events}


# ---------------------------------------------------------------- 汇总

def event_cost(book, model, inp, out, cached, thoughts):
    """inp 含缓存；思考按输出价；未解析的 unknown 检查点模型不计价。"""
    if model == "unknown" and book.pricing_id(model) is None:
        return 0.0
    price = book.price(model)
    return (max(inp - cached, 0) * price["in"] + cached * price["cache_read"]
            + (out + thoughts) * price["out"]) / 1e6


def _local_day_hour(stamp):
    return usage_local_day_hour(stamp)


def _new_row():
    return {"in": 0, "out": 0, "cached": 0, "thoughts": 0, "cost": 0.0}


def _new_day():
    return dict(_new_row(), models={})


def _add(target, values):
    for key in _FIELDS:
        target[key] += values[key]
    target["cost"] += values["cost"]


def valid_entry(entry):
    events = entry.get("events")
    return (isinstance(entry.get("sig"), str) and isinstance(entry.get("mtime"), int)
            and isinstance(entry.get("rank"), int) and isinstance(events, list)
            and all(isinstance(e, dict) and isinstance(e.get("model"), str)
                    and all(type(e.get(k)) is int for k in _FIELDS) for e in events))


def scan(book, ranges, cache_dir=None, dirs=None):
    ledger.observe_usage_zone()
    files = session_files(dirs)
    # 会话库的新数据可能全在 -wal 里，签名把它算上
    signatures = [(path, _shared.sqlite_signature(path)) if path.endswith(".db") else path for path in files]
    parts = {"dirs": dirs, "files": memo.files_digest([p for p in signatures if isinstance(p, str)]),
             "databases": [p for p in signatures if not isinstance(p, str)], "rules": RULES_VERSION}
    return memo.run(TOOL, parts, lambda: _scan(book, ranges, cache_dir, files), book, ranges, cache_dir)


def _scan(book, ranges, cache_dir, files):
    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    entries = {}
    for path in files:
        try:
            st = os.stat(path)
        except OSError:
            continue
        database = path.endswith(".db")
        signature = _shared.sqlite_signature(path) if database else f"{st.st_mtime_ns}:{st.st_size}"
        entry = cache.files.get(path)
        if not entry or entry.get("sig") != signature:
            parsed = load_database(path) if database else load_session_file(path)
            if parsed is None or parsed is NOTHING:
                # 这一刻读不了（库被锁、打不开）：本轮结果不留作复用，下一轮重读。
                # 两种情况都沿用上次的结果，没有就跳过
                if parsed is None:
                    memo.mark_incomplete()
                if entry:
                    entries[path] = entry
                continue
            entry = parsed
            entry.update(sig=signature, mtime=st.st_mtime_ns)
            cache.put(path, entry)
        entries[path] = entry
    cache.keep_only(entries)
    cache.save()
    return summarize(entries, book, ranges)


def summarize(entries, book, ranges):
    # 同一会话的多份文件：会话库 > 变更日志 > 快照，再比最后更新时间、文件修改时间
    chosen = {}
    for path, entry in entries.items():
        sid = entry.get("sid") or path
        score = (entry["rank"], entry.get("updated") or "", entry["mtime"])
        if sid not in chosen or score > chosen[sid][0]:
            chosen[sid] = (score, entry)

    # Antigravity 会话库（rank == 3）跨分叉会话按响应 ID 去重；顺序稳定，保留最先出现的那份
    seen_db_rkeys = set()
    deduped_days = set()
    days = {}
    for sid, (_, entry) in sorted(chosen.items(), key=lambda item: (item[1][1]["rank"], item[1][1].get("updated") or "", item[0])):
        is_db = entry.get("rank") == 3
        for event in entry["events"]:
            located = _local_day_hour(event.get("ts"))
            if is_db:
                rkeys = event.get("rkeys") or ()
                if rkeys:
                    if any(k in seen_db_rkeys for k in rkeys):
                        if located is not None:
                            deduped_days.add(located[0])
                        continue
                    seen_db_rkeys.update(rkeys)
            if located is None:
                continue
            model = event.get("model") or "unknown"
            values = {key: event[key] for key in _FIELDS}
            values["cost"] = event_cost(book, model, *(values[k] for k in _FIELDS))
            day = days.setdefault(located[0], dict(
                _new_day(), sessions=set(), hours=[0] * 24,
                _ledger_version=LEDGER_VERSION, _role_pricing_version=ROLE_PRICING_VERSION))
            if located[0] in deduped_days:
                day["_ledger_version"] = LEDGER_VERSION + 1
            if event.get("timing"):
                ttft, stream = event["timing"]
                # 流式时长包含思考过程，分子只算可见回复会让思考越多的模型看起来越慢
                perf.add_sample(day.setdefault("perf", {}), model, values["out"] + values["thoughts"], stream, ttft)
            _add(day, values)
            day["sessions"].add(sid)
            day["hours"][located[1]] += values["in"] + values["out"] + values["thoughts"]
            _add(day["models"].setdefault(model, _new_row()), values)
    for day_key in deduped_days:
        if day_key in days:
            days[day_key]["_ledger_version"] = LEDGER_VERSION + 1

    buckets = {key: dict(_new_day(), sessions=set()) for key in RANGE_KEYS}
    for day_key, day in days.items():   # 会话数只能来自现存日志（被清掉的日志无从归属）
        for key in ranges.keys_for(day_key):
            buckets[key]["sessions"].update(day["sessions"])
    for day_key, day in ledger.reconcile("gemini", days).items():
        for key in ranges.keys_for(day_key):
            bucket = buckets[key]
            _add(bucket, {field: day.get(field, 0) for field in (*_FIELDS, "cost")})
            if day.get("perf"):
                perf.merge(bucket.setdefault("perf", {}), day["perf"])
            for model, usage in (day.get("models") or {}).items():
                _add(bucket["models"].setdefault(model, _new_row()),
                     {field: usage.get(field, 0) for field in (*_FIELDS, "cost")})
    for day in days.values():
        day["sessions"] = sorted(day["sessions"])
    return {"ranges": {key: format_range(bucket, book) for key, bucket in buckets.items()}, "days": days}


def group_key(model, book):
    """模型行按什么合并：Antigravity 的推理档写法（-high 等）合到实际模型，角色名保留原写法。"""
    normalized = book.normalize(model) or ""
    bare = normalized.rsplit("/", 1)[-1]
    reference = book.alias(model)
    if reference is not None and reference == _EFFORT.get(bare):
        return reference
    if reference and bare in _ROLE_MODELS:
        return bare
    return normalized if normalized in _ANTIGRAVITY_MODELS else model


def _row_cost(row, price):
    return (row["in"] / 1e6 * price["in"] + (row["out"] + row["thoughts"]) / 1e6 * price["out"]
            + row["cached"] / 1e6 * price["cache_read"])


def format_range(bucket, book):
    """输入按非缓存部分展示（与 Codex 一致）；成本按模型行以当前价格重算。"""
    grouped = {}
    for model, usage in bucket["models"].items():
        row = grouped.setdefault(group_key(model, book), _new_row())
        row["in"] += max(usage["in"] - usage["cached"], 0)
        for key in ("out", "cached", "thoughts", "cost"):
            row[key] += usage[key]
    rows = []
    for model, usage in sorted(grouped.items(), key=lambda item: -item[1]["cost"]):
        unpriced_unknown = model == "unknown" and book.pricing_id(model) is None
        price = {"in": 0.0, "out": 0.0, "cache_read": 0.0} if unpriced_unknown else book.price(model)
        row = {"name": display_name(model), **usage,
               "pin": price["in"], "pout": price["out"], "pcr": price["cache_read"]}
        identity = book.alias(model) or book.normalize(model)
        if book.in_catalog(identity):
            row["model_id"] = identity
        rows.append(row)
    total_in = bucket["in"]
    result = {"hit": (bucket["cached"] / total_in * 100) if total_in else 0.0,
              "in": max(total_in - bucket["cached"], 0), "out": bucket["out"], "cached": bucket["cached"],
              "thoughts": bucket["thoughts"], "cost": bucket["cost"], "models": rows,
              "sessions": len(bucket["sessions"]),
              "perf": perf.summary(bucket.get("perf"), lambda m: display_name(group_key(m, book)))}
    return _shared.reprice_rows(result, book, _row_cost)
