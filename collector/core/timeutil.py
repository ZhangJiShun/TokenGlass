"""时间：解析日志时间戳、换成本地日期，以及“今天 / 本周 / 本月……”这些统计范围。"""

from bisect import bisect_left
from datetime import date, datetime, timedelta, timezone
from functools import lru_cache

RANGE_KEYS = ("today", "yesterday", "week", "last_week", "month", "year", "all")


@lru_cache(maxsize=32)
def _zone_for(name, offset):
    """优先使用 IANA 时区库（准确处理历史夏令时），不可用时退回记录的固定 UTC 偏移。"""
    try:
        from zoneinfo import ZoneInfo
        return ZoneInfo(name)
    except Exception:
        return timezone(timedelta(seconds=int(offset)))


def usage_local_time(epoch_seconds, past=None):
    """按入账当时的时区把 Unix 秒转成带时区的本地 datetime；无历史记录时按当前系统时区。"""
    if past is None:
        from . import ledger
        past = ledger.usage_calendar_past()
    if past and epoch_seconds <= past[-1][0]:
        ends = [row[0] for row in past]
        index = bisect_left(ends, epoch_seconds)
        if index < len(past):
            _end, name, offset = past[index]
            return datetime.fromtimestamp(epoch_seconds, _zone_for(name, offset))
    return datetime.fromtimestamp(epoch_seconds).astimezone()


def usage_local_day_hour(text, past=None):
    """时间字符串 → 按历史时区时间线换算的 (本地日期 'YYYY-MM-DD', 小时)；解析不了返回 None。"""
    parsed = parse_timestamp(text) if isinstance(text, str) else None
    if parsed is None:
        return None
    try:
        local = usage_local_time(parsed.timestamp(), past=past)
    except (ValueError, OverflowError, OSError):
        return None
    return local.date().isoformat(), local.hour


def parse_timestamp(text):
    """ISO 时间字符串 → 带时区的 datetime；`Z` 结尾按 UTC。解析不了返回 None。"""
    try:
        return datetime.fromisoformat(text.replace("Z", "+00:00"))
    except Exception:
        return None


def epoch(text):
    parsed = parse_timestamp(text)
    return parsed.timestamp() if parsed is not None else None


def local_day(text):
    """时间字符串 → 本地日期 'YYYY-MM-DD'（跨时区时沿用入账当时的时区）；解析不了返回 None。"""
    located = usage_local_day_hour(text)
    return located[0] if located is not None else None


class Ranges:
    """一次采集的统计范围（本地时区）。今天也属于本周、本月、今年。"""

    def __init__(self, now=None):
        now = (now or datetime.now()).astimezone()
        self.today = now.date()
        self.yesterday = self.today - timedelta(days=1)
        self.week = self.today - timedelta(days=self.today.weekday())   # 周一
        self.last_week = self.week - timedelta(days=7)
        self.month = self.today.replace(day=1)
        self.year = self.today.replace(month=1, day=1)

    def keys_for(self, day_key):
        """'YYYY-MM-DD' 属于哪些范围；不是合法日期返回空列表。"""
        try:
            d = date.fromisoformat(day_key)
        except (TypeError, ValueError):
            return []
        keys = ["all"]
        if d == self.today:
            keys.append("today")
        if d == self.yesterday:
            keys.append("yesterday")
        if d >= self.week:
            keys.append("week")
        if self.last_week <= d < self.week:
            keys.append("last_week")
        if d >= self.month:
            keys.append("month")
        if d >= self.year:
            keys.append("year")
        return keys
