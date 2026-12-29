"""Kimi Code CLI 的用量：读会话目录里的 wire.jsonl，按天汇总 token（不估成本）。

口径见 docs/collector-spec/kimicode.md。两代写法：
- 协议 1：会话根目录 wire.jsonl，StatusUpdate（子代理的包在 SubagentEvent 里）带 token_usage；
- 协议 1.5：每个代理一个 agents/<代理>/wire.jsonl，usage.record 带 usage 和模型名。
过渡版本两种并存时，根 wire 里与代理 wire 相同的记录只算一次。不读 server/events 等镜像目录。
"""

import glob
import hashlib
import json
import math
import os
from datetime import datetime

from ..core import ledger, paths, perf
from ..core.cache import ToolCache
from ..core.timeutil import RANGE_KEYS, parse_timestamp
from . import _shared, pi

TOOL = "kimicode"
COST_VERSION = 6   # 账本按它判断新记录能否替换旧记录
RULES_VERSION = 3   # 3：纳入桌面端内置会话、跨根目录副本去重与 step.end 耗时


def desktop_home():
    """Kimi 桌面端内置 Kimi Code 实例的数据目录（仅用于统计本机用量，绝不用于 CLI 额度查询）。"""
    return os.path.join(paths.home(), "Library", "Application Support", "kimi-desktop",
                        "daimon-share", "daimon", "runtime", "kimi-code", "home")


def roots(include_desktop=False):
    configured = (os.environ.get("TOKEI_KIMI_DIR") or os.environ.get("KIMI_CODE_HOME")
                  or os.environ.get("KIMI_SHARE_DIR"))
    if configured:
        candidates = [configured]
    else:
        candidates = [os.path.join(paths.home(), ".kimi-code"), os.path.join(paths.home(), ".kimi")]
        if include_desktop:
            candidates.append(desktop_home())
    result, seen = [], set()
    for candidate in candidates:
        root = os.path.abspath(os.path.expanduser(candidate))
        key = os.path.normcase(os.path.realpath(root))
        if key not in seen:
            seen.add(key)
            result.append(root)
    return result


def wire_groups():
    """每个会话一组：([代理 wire...], 根 wire 或 None)。"""
    groups = []
    for root in roots(include_desktop=True):
        sessions_dir = glob.escape(os.path.join(root, "sessions"))
        for session_dir in glob.glob(os.path.join(sessions_dir, "*", "*")):
            if not os.path.isdir(session_dir):
                continue
            agents = sorted(os.path.abspath(p) for p in glob.glob(
                os.path.join(glob.escape(session_dir), "agents", "*", "wire.jsonl")) if os.path.isfile(p))
            main = os.path.join(session_dir, "wire.jsonl")
            main = os.path.abspath(main) if os.path.isfile(main) else None
            if agents or main:
                groups.append((agents, main))
    return groups


def session_of(path):
    """wire 属于哪个会话：协议 1.5 取会话目录 state.json 的 id（没有就用目录名），协议 1 用目录名。"""
    agent_dir = os.path.dirname(path)
    if os.path.basename(os.path.dirname(agent_dir)) == "agents":
        session_dir = os.path.dirname(os.path.dirname(agent_dir))
        state = _shared.read_json(os.path.join(session_dir, "state.json"), {})
        state = state if isinstance(state, dict) else {}
        return str(state.get("id") or os.path.basename(session_dir))
    return os.path.basename(agent_dir)


def project_map():
    """老协议的会话目录名是工作目录路径的 md5（可带运行环境前缀）：从各数据根的 kimi.json 反查路径。"""
    result = {}
    for root in roots(include_desktop=True):
        metadata = _shared.read_json(os.path.join(root, "kimi.json"), {})
        for item in metadata.get("work_dirs", []) if isinstance(metadata, dict) else []:
            project = item.get("path") if isinstance(item, dict) else None
            if not isinstance(project, str) or not project:
                continue
            digest = hashlib.md5(project.encode("utf-8")).hexdigest()
            result[digest] = project
            kaos = item.get("kaos")
            if isinstance(kaos, str) and kaos:
                result[f"{kaos}_{digest}"] = project
    return result


def project_of(path, legacy):
    """wire 所属会话的工作目录：协议 1.5 取会话目录 state.json 的 cwd，协议 1 用目录名反查。"""
    agent_dir = os.path.dirname(path)
    if os.path.basename(os.path.dirname(agent_dir)) == "agents":
        state = _shared.read_json(os.path.join(os.path.dirname(os.path.dirname(agent_dir)), "state.json"), {})
        project = state.get("cwd") if isinstance(state, dict) else None
        return project if isinstance(project, str) and project else None
    return legacy.get(os.path.basename(os.path.dirname(agent_dir)))


def _token(value):
    try:
        return max(int(value or 0), 0)
    except (TypeError, ValueError, OverflowError):
        return 0


def _moment(record, key):
    """秒或毫秒时间戳，或 ISO 字符串 → 本地时间。"""
    value = record.get(key)
    try:
        epoch = float(value)
        if not math.isfinite(epoch):
            return None
        if epoch > 100_000_000_000:
            epoch /= 1000
        return datetime.fromtimestamp(epoch).astimezone()
    except (TypeError, ValueError, OverflowError, OSError):
        parsed = parse_timestamp(value) if isinstance(value, str) else None
        return parsed.astimezone() if parsed is not None else None


def _status_updates(message, scope="main"):
    """消息 → (所属代理, StatusUpdate 内容)；子代理事件递归展开，代理名接在路径后面。"""
    if not isinstance(message, dict) or not isinstance(message.get("payload"), dict):
        return
    payload = message["payload"]
    if message.get("type") == "SubagentEvent":
        agent = payload.get("agent_id") or payload.get("parent_tool_call_id") or payload.get("task_tool_call_id")
        yield from _status_updates(payload.get("event"), f"{scope}/{agent}" if isinstance(agent, str) and agent else scope)
    elif message.get("type") == "StatusUpdate":
        yield scope, payload


def _usage_tuple(usage):
    return (_token(usage.get("inputOther")), _token(usage.get("output")),
            _token(usage.get("inputCacheRead")), _token(usage.get("inputCacheCreation")))


def read_wire(path, exclude=None, seen=None):
    """一个 wire → 逐日用量。

    exclude：记录键 → 次数，命中就跳过并减一（根 wire 扣掉代理 wire 里已有的记录，或跨根目录副本去重）；
    seen：传进来就把本文件每条记录的键计进去。协议 1.5 的记录没有 ID，按时刻 + 模型 + 四个数定身份；
    协议 1 有消息 ID 就用它。"""
    days, seen_messages = {}, set()
    track = exclude is not None or seen is not None
    pending_step = None   # (时间ms, 四元组, 解码秒, 首字秒)

    def counted(key):
        if exclude and exclude.get(key, 0) > 0:
            exclude[key] -= 1
            return False
        if seen is not None:
            seen[key] = seen.get(key, 0) + 1
        return True

    def add(when, inp, out, cr, cw, model=None, timing=None):
        day = days.setdefault(when.date().isoformat(), _shared.new_day())
        _shared.add_usage(day, inp, out, cr, cw, model=model)
        day["hours"][when.hour] += inp + out + cr + cw
        if timing is not None and out > 0:
            decode_sec, ttft_sec = timing
            perf.add_sample(day.setdefault("perf", {}), model or "unknown", out, decode_sec, ttft_sec)

    try:
        with open(path, "r", encoding="utf-8", errors="ignore") as handle:
            for line in handle:
                if ('"usage.record"' not in line and '"StatusUpdate"' not in line
                        and '"SubagentEvent"' not in line and '"context.append_loop_event"' not in line):
                    continue
                try:
                    record = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(record, dict):
                    continue
                if record.get("type") == "context.append_loop_event":
                    event = record.get("event")
                    when = _moment(record, "time")
                    if isinstance(event, dict) and event.get("type") == "step.end" and when is not None:
                        usage = event.get("usage")
                        decode_ms = _token(event.get("llmServerDecodeMs"))
                        ttft_ms = event.get("llmFirstTokenLatencyMs")
                        if isinstance(usage, dict) and decode_ms > 0:
                            ttft_sec = (_token(ttft_ms) / 1000.0) if isinstance(ttft_ms, (int, float)) and ttft_ms >= 0 else None
                            pending_step = (round(when.timestamp() * 1000), _usage_tuple(usage),
                                            decode_ms / 1000.0, ttft_sec)
                    continue
                if record.get("type") == "usage.record":
                    usage, when = record.get("usage"), _moment(record, "time")
                    if not isinstance(usage, dict) or when is None:
                        continue
                    values = _usage_tuple(usage)
                    if not sum(values):
                        continue
                    when_ms = round(when.timestamp() * 1000)
                    timing = None
                    if pending_step is not None:
                        step_ms, step_values, decode_sec, ttft_sec = pending_step
                        if abs(when_ms - step_ms) <= 1000 and step_values == values:
                            timing = (decode_sec, ttft_sec)
                        pending_step = None
                    model = record.get("model")
                    model = model if isinstance(model, str) and model.strip() else None
                    if track and not counted(("u", when_ms, model) + values):
                        continue
                    add(when, *values, model=model, timing=timing)
                    continue
                when = _moment(record, "timestamp")
                if when is None:
                    continue
                for scope, payload in _status_updates(record.get("message")):
                    usage = payload.get("token_usage")
                    if not isinstance(usage, dict):
                        continue
                    message_id = payload.get("message_id")
                    if isinstance(message_id, str) and message_id:
                        if f"{scope}:{message_id}" in seen_messages:
                            continue
                        seen_messages.add(f"{scope}:{message_id}")
                    else:
                        message_id = None
                    values = (_token(usage.get("input_other")), _token(usage.get("output")),
                              _token(usage.get("input_cache_read")), _token(usage.get("input_cache_creation")))
                    if not sum(values):
                        continue
                    key = ("m", scope, message_id) if message_id else \
                        ("t", round(when.timestamp() * 1000), scope) + values
                    if track and not counted(key):
                        continue
                    add(when, *values)
    except OSError:
        return {}
    return days


def _signature(path):
    try:
        st = os.stat(path)
        return f"{st.st_mtime_ns}:{st.st_size}"
    except OSError:
        return None


def valid_entry(entry):
    return isinstance(entry.get("sig"), str) and isinstance(entry.get("days"), dict) \
        and isinstance(entry.get("sid"), str)


def scan(book, ranges, cache_dir=None):
    groups = wire_groups()
    # 两种写法并存的会话：根 wire 要扣掉代理 wire 的记录，代理 wire 一变根 wire 就得重算
    mirrors = {main: tuple(agents) for agents, main in groups if main and agents}
    files = sorted({p for agents, main in groups for p in agents + ([main] if main else [])})
    # 跨根目录同会话副本（例如 CLI 与桌面端之间导入的会话）：各份都保留独有记录，只剔除重复项
    file_sids = {path: session_of(path) for path in files}
    by_sid = {}
    for path in files:
        by_sid.setdefault(file_sids[path], []).append(path)
    cross_root_deps = {}
    for sid, members in by_sid.items():
        if len(members) < 2:
            continue
        ordered = sorted(members, key=lambda p: (0 if "/agents/" in p.replace("\\", "/") else 1, p))
        earlier = []
        for path in ordered:
            # 同一目录下的 root/agent 镜像关系已由 mirrors 处理，这里只补跨会话目录的同 sid 副本
            path_session_dir = (os.path.dirname(os.path.dirname(os.path.dirname(path)))
                                if "/agents/" in path.replace("\\", "/") else os.path.dirname(path))
            deps = []
            for prev in earlier:
                prev_session_dir = (os.path.dirname(os.path.dirname(os.path.dirname(prev)))
                                    if "/agents/" in prev.replace("\\", "/") else os.path.dirname(prev))
                if prev_session_dir != path_session_dir:
                    deps.append(prev)
            if deps:
                cross_root_deps[path] = tuple(deps)
            earlier.append(path)

    cache = ToolCache(TOOL, RULES_VERSION, cache_dir, valid_entry=valid_entry).load()
    legacy_projects = project_map()
    entries = {}
    for path in files:
        signature = _signature(path)
        if signature is None:
            continue
        mirror_of = mirrors.get(path) or ()
        extra_deps = cross_root_deps.get(path) or ()
        all_deps = mirror_of + extra_deps
        if all_deps:
            signature += ":" + "|".join(f"{p}:{_signature(p) or '-'}" for p in all_deps)
        sid = file_sids[path]
        entry = cache.files.get(path)
        if not entry or entry.get("sig") != signature:
            exclude = None
            if all_deps:
                exclude = {}
                for dep in all_deps:
                    read_wire(dep, seen=exclude)
            entry = {"sig": signature, "days": read_wire(path, exclude=exclude), "sid": sid}
            cache.put(path, entry)
        if entry.get("sid") != sid:
            entry = dict(entry, sid=sid)
            cache.put(path, entry)
        # 工作目录可能在日志不变时改变（kimi.json、state.json），不进缓存签名，每轮重新取
        entry = dict(entry, proj=project_of(path, legacy_projects))
        entries[path] = entry
    cache.keep_only(entries)
    cache.save()

    days, sessions, projects = {}, {}, {}
    for path, entry in entries.items():
        for day_key, day in entry["days"].items():
            if not ranges.keys_for(day_key):
                continue
            _shared.merge_day(days.setdefault(day_key, _shared.new_day()), day)
            sessions.setdefault(day_key, set()).add(entry["sid"] or path)
            if entry.get("proj"):
                projects.setdefault(day_key, set()).add(entry["proj"])
    buckets = {key: _shared.new_bucket() for key in RANGE_KEYS}
    for day_key, day in days.items():
        day["sessions"] = sorted(sessions.get(day_key, set()))
        day["_cost_version"] = COST_VERSION
        day["projects"] = sorted(projects.get(day_key, set()))
    for day_key, day in ledger.reconcile("kimicode", days, _shared.file_sources(entries, "sid")).items():
        for key in ranges.keys_for(day_key):
            _shared.merge_day(buckets[key], day)
            buckets[key]["sessions"].update(day.get("sessions", []))
    return {"ranges": {key: _shared.token_range(bucket, book) for key, bucket in buckets.items()}, "days": days,
            "project_usage_days": pi.project_usage(entries, lambda path, entry: entry["sid"] or path, cost=False)}
