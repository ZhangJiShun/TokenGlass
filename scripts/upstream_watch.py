#!/usr/bin/env python3
"""上游动态：看上游 cclank/tokei 自上次以来改了什么，供每周一的「上游动态报告」使用。

只读上游，不合并：上游代码拉到独立的缓存目录（不在本仓库里加 upstream 远程，免得误合并）。
报告放在 ~/.tokei/upstream-watch/，App 设置「数据与维护」里的「上游动态」读的就是这里的 latest.md
（只有这个文件存在时那一行才出现，所以朋友的 App 不会显示）。

用法：
  python3 scripts/upstream_watch.py collect            拉取上游，打印上次看过之后的新提交、改动文件和发布说明；
                                                       没有新提交时只打印一行 NO_NEW_COMMITS，并记下今天查过
  python3 scripts/upstream_watch.py collect --since A --until B   看指定区间（试写样例用，不改记录）
  python3 scripts/upstream_watch.py cache-path         上游缓存仓库的位置（要看具体改动时 git -C <它> show <提交>）
  python3 scripts/upstream_watch.py finish --report 报告.md --tip <提交号>
                                                       报告存档为 reports/<日期>.md、更新 latest.md，并记下看到哪了
  python3 scripts/upstream_watch.py pending            检查是否有尚未自动同步的新周报，并输出精简本机上下文
  python3 scripts/upstream_watch.py record-sync --tip <提交号> --status <done|skipped|branch|blocked> [--summary-file 摘要.md]
                                                       回写自动同步结果到周报与 state.json（防重跑）
  python3 scripts/upstream_watch.py verify-live --since <时间戳> [--wait 120]
                                                       核实装机后 TokenGlass 进程存活且 last_usage.json 刷新无报错
"""
import argparse
import datetime
import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

UPSTREAM_URL = "https://github.com/cclank/tokei.git"
UPSTREAM_SLUG = "cclank/tokei"
# 和上游脱钩时停在的提交（v1.0.60）；第一次运行从这里往后看。
FREEZE = "efce938073467f3fec10393ed31e7327fd25ae12"
CACHE = Path(os.environ.get("TOKEI_UPSTREAM_CACHE",
                            Path.home() / "Library" / "Caches" / "tokei-upstream-watch" / "cclank-tokei"))
WATCH_DIR = Path(os.environ.get("TOKEI_UPSTREAM_WATCH_DIR", Path.home() / ".tokei" / "upstream-watch"))
STATE = WATCH_DIR / "state.json"
USAGE_JSON = Path(os.environ.get("TOKEI_USAGE_JSON", Path.home() / ".tokei" / "last_usage.json"))
CONFIG_JSON = Path(os.environ.get("TOKEI_CONFIG_JSON", Path.home() / ".tokei" / "config.json"))
INSTALL_DIR = Path(os.environ.get("TOKEI_INSTALL_DIR", "/Applications"))
AUTO_SYNC_START = "<!-- AUTO_SYNC_START -->"
AUTO_SYNC_END = "<!-- AUTO_SYNC_END -->"
AUTO_SYNC_STATUSES = ("done", "skipped", "branch", "blocked")


def git(*args, check=True):
    return subprocess.run(["git", "-C", str(CACHE), *args], check=check,
                          capture_output=True, text=True).stdout


def sync_cache():
    if not (CACHE / ".git").is_dir():
        CACHE.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "clone", "-q", UPSTREAM_URL, str(CACHE)], check=True)
    git("fetch", "-q", "--tags", "--force", "origin")
    return git("rev-parse", "origin/HEAD").strip()


def read_state():
    try:
        state = json.loads(STATE.read_text())
        return state if isinstance(state, dict) else {}
    except (OSError, ValueError):
        return {}


def last_seen():
    return read_state().get("last_seen") or FREEZE


def write_state(**updates):
    """更新 state.json；checked_at 是最近一次检查的日期（设置里据此显示「无新提交」）。"""
    WATCH_DIR.mkdir(parents=True, exist_ok=True)
    state = read_state()
    state.update(updates)
    STATE.write_text(json.dumps(state, ensure_ascii=False) + "\n")


def releases_between(since_date, until_date):
    out = subprocess.run(["gh", "api", f"repos/{UPSTREAM_SLUG}/releases?per_page=30"],
                         capture_output=True, text=True)
    if out.returncode != 0:
        return None
    result = []
    for rel in json.loads(out.stdout):
        published = (rel.get("published_at") or "")[:19]
        if since_date < published <= until_date:
            result.append(rel)
    return sorted(result, key=lambda r: r.get("published_at") or "")


def collect(since, until, record=False):
    tip = sync_cache()
    until_sha = git("rev-parse", until or tip).strip()
    since_sha = git("rev-parse", since).strip()
    shas = git("rev-list", "--reverse", f"{since_sha}..{until_sha}").split()
    if not shas:
        if record:
            write_state(last_seen=since_sha, checked_at=datetime.date.today().isoformat())
        print("NO_NEW_COMMITS")
        print(f"TIP {until_sha}")
        return 0

    fmt = "%cI"
    since_date = git("log", "-1", f"--format={fmt}", since_sha).strip()[:19]
    until_date = git("log", "-1", f"--format={fmt}", until_sha).strip()[:19]
    print(f"# 上游新动态：{len(shas)} 个提交（{since_date[:10]} 之后，到 {until_date[:10]}）")
    print(f"TIP {until_sha}")
    print(f"缓存仓库：{CACHE}（看具体改动：git -C {CACHE} show <提交号>）\n")

    rels = releases_between(since_date, until_date)
    print("## 发布说明")
    if rels is None:
        print("（gh 读不到发布页，只看提交）\n")
    elif not rels:
        print("（这段时间没有发布新版本）\n")
    for rel in rels or []:
        print(f"### {rel.get('tag_name')}（{(rel.get('published_at') or '')[:10]}）")
        print((rel.get("body") or "（无说明）").strip() + "\n")

    print("## 提交")
    for sha in shas:
        meta = git("log", "-1", "--format=%h%x00%cI%x00%an%x00%s%x00%b", sha).split("\x00")
        short, date, author, subject, body = (meta + [""] * 5)[:5]
        parents = git("rev-list", "--parents", "-n", "1", sha).split()
        merge = len(parents) > 2
        print(f"### {short} {date[:10]} {author}{' （合并）' if merge else ''}")
        print(subject)
        if body.strip():
            print(body.strip())
        if not merge:
            stat = git("show", "--numstat", "--format=", sha).strip()
            if stat:
                print("改动文件（增 删 路径）：")
                for line in stat.splitlines():
                    print("  " + line)
        print()
    return 0


def finish(report, tip):
    WATCH_DIR.mkdir(parents=True, exist_ok=True)
    reports = WATCH_DIR / "reports"
    reports.mkdir(exist_ok=True)
    day = datetime.date.today().isoformat()
    dated = reports / f"{day}.md"
    shutil.copyfile(report, dated)
    shutil.copyfile(report, WATCH_DIR / "latest.md")
    write_state(last_seen=tip, reported_at=day, checked_at=day)
    print(f"报告已存：{dated}；latest.md 已更新；下次从 {tip[:10]} 往后看")
    return 0


def _num(value):
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) else 0


def _range_metric(row, keys=("tokens", "in", "out", "sessions")):
    if not isinstance(row, dict):
        return 0
    return sum(_num(row.get(k)) for k in keys)


def _read_json_dict(path):
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _active_tool_lines(usage_path=None):
    data = _read_json_dict(usage_path or USAGE_JSON)
    lines = []
    for name in sorted(data):
        item = data[name]
        if not isinstance(item, dict):
            continue
        ranges = item.get("ranges") if isinstance(item.get("ranges"), dict) else {}
        month = ranges.get("month") if isinstance(ranges.get("month"), dict) else {}
        year = ranges.get("year") if isinstance(ranges.get("year"), dict) else {}
        quota = item.get("quota") if isinstance(item.get("quota"), dict) else {}
        quota_ok = quota.get("available") is True
        if _range_metric(month) <= 0 and _range_metric(year) <= 0 and not quota_ok:
            continue
        m_tokens = int(_num(month.get("tokens")) or (_num(month.get("in")) + _num(month.get("out"))))
        y_tokens = int(_num(year.get("tokens")) or (_num(year.get("in")) + _num(year.get("out"))))
        y_sessions = int(_num(year.get("sessions")))
        lines.append(f"- {name}: month_tokens={m_tokens} year_tokens={y_tokens} year_sessions={y_sessions} quota={quota_ok}")
    return lines


def _quota_flag_lines(config_path=None):
    config = _read_json_dict(config_path or CONFIG_JSON)
    return [
        f"- {key}: {str(config[key]).lower()}"
        for key in sorted(config)
        if key.endswith("_quota_enabled") and isinstance(config[key], bool)
    ]


def pending():
    state = read_state()
    latest = WATCH_DIR / "latest.md"
    tip = state.get("last_seen")
    reported_at = state.get("reported_at")
    synced_tip = state.get("auto_synced_tip")
    if not latest.is_file() or not tip or not reported_at:
        print("NO_PENDING_REPORT")
        print(f"TIP {tip or ''}")
        print("STATUS missing_report")
        return 0
    if synced_tip == tip:
        print("NO_PENDING_REPORT")
        print(f"TIP {tip}")
        print("STATUS already_synced")
        return 0
    print("PENDING_REPORT")
    print(f"TIP {tip}")
    print(f"REPORT_DATE {reported_at}")
    print(f"REPORT_PATH {latest}")
    print(f"CACHE_PATH {CACHE}")
    print("\n## ACTIVE_TOOLS")
    tools = _active_tool_lines()
    print("\n".join(tools) if tools else "（无）")
    print("\n## ENABLED_QUOTA_FLAGS")
    flags = _quota_flag_lines()
    print("\n".join(flags) if flags else "（无）")
    return 0


def _inject_auto_sync_block(text, summary_md):
    body = summary_md.strip()
    if not body:
        return text
    if not re.search(r"(?m)^##\s+自动同步结果\s*$", body):
        body = "## 自动同步结果\n" + body
    block = f"{AUTO_SYNC_START}\n{body}\n{AUTO_SYNC_END}"
    if AUTO_SYNC_START in text and AUTO_SYNC_END in text:
        pattern = re.escape(AUTO_SYNC_START) + r".*?" + re.escape(AUTO_SYNC_END)
        return re.sub(pattern, lambda _m: block, text, count=1, flags=re.S)
    list_heading = re.search(r"(?m)^##\s+清单\s*$", text)
    if list_heading:
        head = text[:list_heading.start()].rstrip("\n")
        tail = text[list_heading.start():]
        return f"{head}\n\n{block}\n\n{tail}"
    summary_line = re.search(r"(?m)^\*\*一句话\*\*[^\n]*$", text)
    if summary_line:
        head = text[:summary_line.end()].rstrip("\n")
        tail = text[summary_line.end():].lstrip("\n")
        return f"{head}\n\n{block}\n\n{tail}" if tail else f"{head}\n\n{block}\n"
    title_line = re.search(r"(?m)^#\s+[^\n]*$", text)
    if title_line:
        head = text[:title_line.end()].rstrip("\n")
        tail = text[title_line.end():].lstrip("\n")
        return f"{head}\n\n{block}\n\n{tail}" if tail else f"{head}\n\n{block}\n"
    return f"{text.rstrip()}\n\n{block}\n" if text.strip() else f"{block}\n"


def record_sync(tip, status, summary_file=None):
    state = read_state()
    today = datetime.date.today().isoformat()
    if summary_file:
        summary_md = Path(summary_file).read_text(encoding="utf-8")
        targets = [WATCH_DIR / "latest.md"]
        reported_at = state.get("reported_at")
        if reported_at:
            dated = WATCH_DIR / "reports" / f"{reported_at}.md"
            if dated.is_file():
                targets.append(dated)
        for target in targets:
            if target.is_file():
                updated = _inject_auto_sync_block(target.read_text(encoding="utf-8"), summary_md)
                target.write_text(updated, encoding="utf-8")
    write_state(auto_synced_tip=tip, auto_synced_at=today, auto_sync_status=status)
    print(f"已记录同步结果：{status}（{tip[:10]}，{today}）")
    return 0


def _collect_usage_errors(data):
    errors = []
    for name, item in sorted(data.items()):
        if not isinstance(item, dict):
            continue
        if item.get("error"):
            errors.append(f"{name}.error={item['error']}")
        quota = item.get("quota")
        if isinstance(quota, dict) and quota.get("error"):
            errors.append(f"{name}.quota.error={quota['error']}")
    return errors


def verify_live(since, wait=120):
    installed_bin = str(INSTALL_DIR / "TokenGlass.app" / "Contents" / "MacOS" / "TokenGlass")
    deadline = time.monotonic() + max(0, wait)
    up = False
    fresh = False
    while True:
        proc = subprocess.run(["pgrep", "-f", installed_bin], capture_output=True, text=True)
        up = proc.returncode == 0
        try:
            fresh = USAGE_JSON.is_file() and int(USAGE_JSON.stat().st_mtime) >= int(since)
        except OSError:
            fresh = False
        if up and fresh:
            break
        if time.monotonic() >= deadline:
            break
        time.sleep(3)
    if not up:
        print(f"LIVE_FAIL process_not_running ({installed_bin})")
        return 1
    if not fresh:
        print(f"LIVE_FAIL usage_not_refreshed ({USAGE_JSON} since {int(since)})")
        return 1
    try:
        data = json.loads(USAGE_JSON.read_text(encoding="utf-8"))
        if not isinstance(data, dict):
            raise ValueError("top-level JSON is not an object")
    except (OSError, ValueError) as exc:
        print(f"LIVE_FAIL invalid_usage_json ({exc})")
        return 1
    errors = _collect_usage_errors(data)
    if errors:
        print("LIVE_FAIL errors=" + "; ".join(errors))
        return 1
    mtime = int(USAGE_JSON.stat().st_mtime)
    print(f"LIVE_OK process_running=true usage_mtime={mtime} tools={len(data)} errors=0")
    return 0


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("collect")
    c.add_argument("--since")
    c.add_argument("--until")
    sub.add_parser("cache-path")
    f = sub.add_parser("finish")
    f.add_argument("--report", required=True)
    f.add_argument("--tip", required=True)
    sub.add_parser("pending")
    r = sub.add_parser("record-sync")
    r.add_argument("--tip", required=True)
    r.add_argument("--status", required=True, choices=AUTO_SYNC_STATUSES)
    r.add_argument("--summary-file")
    v = sub.add_parser("verify-live")
    v.add_argument("--since", type=int, required=True)
    v.add_argument("--wait", type=int, default=120)
    args = ap.parse_args()
    if args.cmd == "collect":
        # 只有按记录往后看（每周例行检查）才记下「今天查过」；指定区间试写样例时不改记录。
        return collect(args.since or last_seen(), args.until, record=not (args.since or args.until))
    if args.cmd == "cache-path":
        print(CACHE)
        return 0
    if args.cmd == "pending":
        return pending()
    if args.cmd == "record-sync":
        return record_sync(args.tip, args.status, args.summary_file)
    if args.cmd == "verify-live":
        return verify_live(args.since, args.wait)
    return finish(args.report, args.tip)


if __name__ == "__main__":
    sys.exit(main())
