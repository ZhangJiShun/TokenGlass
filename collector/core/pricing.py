"""价格解析：模型名 → 价格表 ID → 单价，以及各工具的成本公式。

价格来源，后者覆盖前者：内置价 → pricing.json（OpenRouter 目录）→ 覆盖表。
覆盖表 = 内置修正 → （旧目录时）Antigravity 核实价 → 官方价文件 → 用户 pricing_overrides.json。
规则详见 docs/collector-spec/codex.md 第 6 节。
"""

import json
import math
import os
import re
from datetime import datetime

from . import paths
from . import price_data as data

PRICE_FIELDS = ("in", "out", "cache_read", "cache_write")
ZERO_PRICE = {"in": 0.0, "out": 0.0, "cache_read": 0.0, "cache_write": 0.0}

_CONTEXT_SUFFIX = re.compile(r"\[\d+[km]\]$", re.IGNORECASE)
# 版本线：前缀 + 主.次版本 + 档位后缀，如 minimax-m3.1-flash → ("minimax-m", (3, 1), "-flash")
_VERSION_LINE = re.compile(r"^(.*?)(\d+)(?:\.(\d+))?((?:-[a-z][a-z0-9.]*)*)$")
# preview / latest / 日期这类后缀不算档位
_UNSTABLE_TAIL = re.compile(r"(?:-(?:preview|latest|exp|\d{8}|\d{4}-\d{2}-\d{2}|\d{4}))+$")
# 部分网关把 DeepSeek Flash 版本号的小数点写成横杠（如 deepseek-v4-1-flash）
_DEEPSEEK_FLASH_RE = re.compile(
    r"deepseek-v(\d{1,2})(?:[.-](\d{1,2}))?-flash(-\d{4}|-\d{8}|-\d{4}-\d{2}-\d{2})?"
)


def deepseek_flash_name(normalized):
    """规范化名若是带版本号的 DeepSeek Flash（含横杠小数点别名），统一成点号写法；否则 None。"""
    if not normalized or "deepseek-v" not in normalized:
        return None
    match = _DEEPSEEK_FLASH_RE.fullmatch(normalized.rsplit("/", 1)[-1].lower())
    if not match:
        return None
    major, minor, tail = match.groups()
    version = f"{major}.{minor}" if minor else major
    return f"deepseek-v{version}-flash{tail or ''}"


def antigravity_variant_model(normalized):
    """Gemini 实验变体（-control / -trial / 单字母后缀）借用对应基准模型价格；精确条目优先。"""
    if not normalized or not normalized.startswith("google/gemini-"):
        return None
    base = re.sub(r"-(?:control|trial|[a-z])$", "", normalized)
    if base == "google/gemini-4-helium":
        return "google/gemini-helium"
    if base == normalized:
        return None
    effort = _effort_aliases()
    known = set(data.ANTIGRAVITY_ROLE_MODELS.values()) | set(effort.values()) | {"google/gemini-helium"}
    if base in known:
        return base
    return effort.get(base.split("/", 1)[1])

RESERVE_MODEL = "gpt-reserve"
RESERVE_PRICE_MODEL = "openai/gpt-5.6-luna"
CODEX_FALLBACK_PRICE_MODEL = "openai/gpt-5.5"
CODEX_HIGH_CONTEXT = 272_000


def _load_json(path, default):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            return json.load(handle)
    except Exception:
        return default


def valid_price(value):
    return (isinstance(value, (int, float)) and not isinstance(value, bool)
            and math.isfinite(value) and 0 <= value < 1_000_000)


def strip_context_suffix(model):
    """claude-opus-5-5[1m] → claude-opus-5-5（cost-state 里的写法和消息里对齐）。"""
    if not isinstance(model, str):
        return model
    return _CONTEXT_SUFFIX.sub("", model.strip())


def is_reserve_model(model):
    if not isinstance(model, str):
        return False
    return model.strip().lower().rsplit("/", 1)[-1] == RESERVE_MODEL


def _effort_aliases():
    aliases = {}
    for model_id, levels in data.EFFORT_LEVELS:
        provider, bare = model_id.split("/", 1)
        for stem in dict.fromkeys((bare, bare.replace(".", "-"))):
            for level in levels:
                aliases[f"{stem}-{level}"] = model_id
                if provider == "google":
                    aliases[f"{stem}-tiered-{level}"] = model_id
    return aliases


def _with_provider(aliases):
    return {f"{model.split('/', 1)[0]}/{alias}": model for alias, model in aliases.items()}


def _version_line(name):
    """(前缀, (主, 次), 档位, 是否正式版)；认不出版本号返回 None。"""
    base = _UNSTABLE_TAIL.sub("", name)
    match = _VERSION_LINE.match(base)
    if not match:
        return None
    return match.group(1), (int(match.group(2)), int(match.group(3) or 0)), match.group(4), base == name


def _shipped_default(model, price):
    """用户价格文件里的这一项是不是安装包放进去的默认值（当前或以前版本），而不是用户自己改的。"""
    return price == data.BUILTIN_PRICE_FIXES.get(model) or price in data.PREVIOUS_PRICE_FIXES.get(model, ())


class PriceBook:
    """一次采集用的价格表快照。解析结果在实例内记忆，价格文件改了要新建实例。"""

    def __init__(self, catalog=None, overrides=None, official=None, today=None):
        if catalog is None:
            catalog = _load_json(paths.price_file("pricing.json"), {})
        if overrides is None:
            overrides = _load_json(paths.price_file("pricing_overrides.json"), {})
        if official is None:
            official = _load_json(os.path.join(paths.user_dir(), "pricing_official.json"), {})
        catalog = catalog if isinstance(catalog, dict) else {}
        self.catalog = catalog.get("models") if isinstance(catalog.get("models"), dict) else {}
        meta = catalog.get("_meta")
        self.catalog_updated = str((meta.get("updated_at") if isinstance(meta, dict) else None) or "")
        self.today = today or datetime.now().astimezone().date().isoformat()
        self.user_overrides = overrides if isinstance(overrides, dict) else {}
        self.official = self._valid_official(official)
        self.overrides, self.aliases = self._merge_overrides()
        self._index = None
        self._memo = {}

    # ---------- 价格来源 ----------

    @staticmethod
    def _valid_official(payload):
        models = payload.get("models") if isinstance(payload, dict) else None
        if not isinstance(models, dict):
            return {}
        result = {}
        for model, price in models.items():
            if not (isinstance(model, str) and model.startswith("openai/") and isinstance(price, dict)):
                continue
            if price.get("source") != data.OPENAI_PRICING_SOURCE:
                continue
            if not all(valid_price(price.get(k)) for k in ("in", "out", "cache_read")):
                continue
            if "cache_write" in price and not valid_price(price["cache_write"]):
                continue
            if price["in"] > 0 and price["out"] > 0:
                result[model] = price
        return result

    def _merge_overrides(self):
        models = {model: dict(price) for model, price in data.BUILTIN_PRICE_FIXES.items()}
        effort = _effort_aliases()
        antigravity_models = set(data.ANTIGRAVITY_ROLE_MODELS.values()) | set(effort.values()) | {"google/gemini-helium"}
        if self.catalog_updated[:10] < data.ANTIGRAVITY_PRICES_VERIFIED_ON:
            models.update({model: dict(data.BASE_PRICES[model]) for model in antigravity_models})
        for model, changes in data.SCHEDULED_PRICE_CHANGES.items():
            for start, price in changes:   # 按生效日先后排列，后生效的盖前面的
                if start <= self.today:
                    models[model] = {**models.get(model, {}), **price}
        for model, price in self.official.items():
            models[model] = {**models.get(model, {}),
                             **{key: price[key] for key in PRICE_FIELDS if key in price}}
        user_models = self.user_overrides.get("models")
        if isinstance(user_models, dict):
            for model, price in user_models.items():
                # 安装时复制的内置默认值（含以前版本的）让位给内置修正和官方价；真正的自定义值仍优先
                if _shipped_default(model, price):
                    continue
                if isinstance(price, dict):
                    models[model] = {**models.get(model, {}), **price}
        user_aliases = self.user_overrides.get("aliases")
        aliases = dict(user_aliases) if isinstance(user_aliases, dict) else {}
        aliases.update(data.ANTIGRAVITY_ROLE_MODELS)
        aliases.update(_with_provider(data.ANTIGRAVITY_ROLE_MODELS))
        aliases.update(data.EXTRA_ALIASES)
        aliases.update(effort)
        aliases.update(_with_provider(effort))
        return models, aliases

    def in_catalog(self, model_id):
        return bool(model_id) and (model_id in self.overrides or model_id in self.catalog
                                   or model_id in data.BASE_PRICES)

    # ---------- 名字解析 ----------

    def _catalog_index(self):
        if self._index is None:
            by_name, lines = {}, {}
            for table in (data.BASE_PRICES, self.catalog, self.overrides):
                for model_id, price in table.items():
                    if ("/" not in model_id or ":" in model_id
                            or model_id.startswith("openrouter/") or not isinstance(price, dict)):
                        continue
                    if (price.get("in") or 0) < 0 or (price.get("out") or 0) < 0:
                        continue
                    provider, name = model_id.lower().rsplit("/", 1)
                    by_name.setdefault(name, set()).add(model_id)
                    line = _version_line(name)
                    if line:
                        prefix, version, tier, stable = line
                        lines.setdefault(prefix, set()).add((provider, version, tier, stable, model_id))
            self._index = {"names": by_name, "lines": lines}
        return self._index

    def _bare_name_id(self, name):
        matches = self._catalog_index()["names"].get(name)
        return next(iter(matches)) if matches and len(matches) == 1 else None

    def normalize(self, model):
        """日志里的模型名 → OpenRouter 风格的 厂商/型号。"""
        key = ("norm", model)
        if key in self._memo:
            return self._memo[key]
        result = self._normalize(model)
        self._memo[key] = result
        return result

    def _normalize(self, model):
        m = (model or "").strip().lower()
        if not m or m == "<synthetic>":
            return None
        m = re.sub(r"^custom[\w-]*:", "", m)
        m = re.sub(r"\s+", "-", m)
        m = re.sub(r"[:\-]free$", "", m)
        last = m.rsplit("/", 1)[-1]
        if last.startswith("muse-"):
            return "meta/" + last
        if "/" in m:
            return m
        if m.startswith("claude"):
            m = _CONTEXT_SUFFIX.sub("", m)
            m = re.sub(r"-(?:\d{8}|latest)$", "", m)
            m = re.sub(r"-(\d+)-(\d+)$", r"-\1.\2", m)
            return "anthropic/" + m
        if re.match(r"(gpt|o\d|chatgpt)", m):
            return "openai/" + m
        for prefix, provider in (("gemini", "google"), ("grok", "x-ai"), ("qwen", "qwen"),
                                 ("deepseek", "deepseek"), ("glm", "z-ai"), ("muse-", "meta"),
                                 ("mimo", "xiaomi"), ("minimax", "minimax")):
            if m.startswith(prefix):
                return f"{provider}/{m}"
        if m == "hy3":
            return "tencent/hy3"
        if m in ("hy3-preview", "hy3 preview"):
            return "tencent/hy3-preview"
        return self._bare_name_id(m) or m

    def alias(self, model):
        value = (model or "").strip()
        explicit = self.aliases.get(value) or self.aliases.get(value.lower())
        if explicit:
            return explicit
        normalized = self.normalize(value)
        mapped = self.aliases.get(normalized)
        if mapped:
            return mapped
        if normalized and not self.in_catalog(normalized):
            return antigravity_variant_model(normalized)
        return None

    def _has_deepseek_flash(self):
        return any(
            provider == "deepseek" and tier == "-flash"
            for entries in self._catalog_index()["lines"].values()
            for provider, _version, tier, _stable, _model_id in entries
        )

    def _predecessor(self, normalized):
        """价格表里没有这个型号时，沿用同一版本线上不高于它的最近版本。"""
        if not normalized:
            return None
        provider, _, name = normalized.lower().rpartition("/")
        flash = deepseek_flash_name(normalized)
        if flash:
            provider, name = "deepseek", flash
            if self.in_catalog("deepseek/" + name):
                return "deepseek/" + name
        line = _version_line(name)
        if not line:
            return None
        prefix, version, tier, _stable = line
        candidates = sorted(c for c in self._catalog_index()["lines"].get(prefix, ())
                            if c[1] <= version and (not provider or c[0] == provider))
        if not provider and len({c[0] for c in candidates}) > 1:
            return None
        # 目录里有 DeepSeek Flash 条目时，Flash 别名绝不回退到无后缀的 Pro 档
        tiers = (tier,) if (flash and self._has_deepseek_flash()) else dict.fromkeys((tier, ""))
        for wanted in tiers:
            same_tier = [c for c in candidates if c[2] == wanted]
            if same_tier:
                return max(same_tier, key=lambda c: (c[1], c[3]))[4]
        return None

    def _keyword_fallback(self, raw):
        low = raw.lower()
        if "gemini" in low:
            return data.GEMINI_PRO_FALLBACK if "pro" in low else data.GEMINI_FLASH_FALLBACK
        for keyword, representative in data.FAMILY_FALLBACKS:
            if keyword in low:
                return representative
        return None

    def resolve(self, model):
        """计价用的价格表 ID；认不出的按关键字粗分，再不行按 Opus 估（偏保守）。"""
        key = ("resolve", model)
        if key not in self._memo:
            self._memo[key] = self._resolve(model)
        return self._memo[key]

    def _resolve(self, model):
        raw = (model or "").strip()
        if not raw or raw.lower() == "<synthetic>":
            return None
        found = self.alias(raw)
        if found:
            return found
        normalized = self.normalize(model)
        if self.in_catalog(normalized):
            return normalized
        predecessor = self._predecessor(normalized)
        if predecessor:
            return predecessor
        if deepseek_flash_name(normalized) and self._has_deepseek_flash():
            return None
        return self._keyword_fallback(raw) or data.DEFAULT_FALLBACK

    def known_or_raw(self, model):
        raw = (model or "").strip()
        if not raw or raw.lower() == "<synthetic>":
            return None
        found = self.alias(raw)
        if found:
            return found
        normalized = self.normalize(raw)
        if self.in_catalog(normalized):
            return normalized
        return self._keyword_fallback(raw) or raw

    def identity(self, model):
        """只认确定的身份：别名、价格表里的归一化名、目录 canonical_slug；认不出保留原名。"""
        key = ("identity", model)
        if key not in self._memo:
            self._memo[key] = self._identity(model)
        return self._memo[key]

    def _identity(self, model):
        raw = (model or "").strip()
        if not raw or raw.lower() == "<synthetic>":
            return None
        found = self.alias(raw)
        if found:
            return found
        normalized = self.normalize(raw)
        if self.in_catalog(normalized):
            return normalized
        for model_id, entry in self.catalog.items():
            slug = entry.get("canonical_slug") if isinstance(entry, dict) else None
            if isinstance(slug, str) and self.normalize(slug) == normalized:
                return model_id
        return raw

    def pricing_id(self, model):
        """这个模型有没有能用的价格：有就返回价格表 ID，没有返回 None。"""
        key = ("pricing", model)
        if key not in self._memo:
            self._memo[key] = self._pricing_id(model)
        return self._memo[key]

    def _pricing_id(self, model):
        found = self.alias((model or "").strip())
        if self.in_catalog(found):
            return found
        normalized = self.normalize(model)
        if self.in_catalog(normalized):
            return normalized
        predecessor = self._predecessor(normalized)
        if predecessor:
            return predecessor
        if deepseek_flash_name(normalized) and self._has_deepseek_flash():
            return None
        known = self.known_or_raw(model)
        if self.in_catalog(known):
            return known
        # GLM-5.2 还没有公开价，按文档写明的等价型号 GLM-5.1 估
        if normalized == "z-ai/glm-5.2" and "z-ai/glm-5.1" in self.catalog:
            return "z-ai/glm-5.1"
        return None

    # ---------- 单价 ----------

    def price(self, model):
        """{in, out, cache_read, cache_write[, write1h]}，每百万 token 美元。"""
        key = ("price", model)
        if key not in self._memo:
            self._memo[key] = self._price(model)
        return self._memo[key]

    def _price(self, model):
        model_id = self.resolve(model)
        if model_id is None:
            return dict(ZERO_PRICE)
        merged = dict(data.BASE_PRICES.get(model_id, {}))
        merged.update(self.catalog.get(model_id, {}))
        merged.update(self.overrides.get(model_id, {}))
        result = {field: merged.get(field, 0.0) for field in PRICE_FIELDS}
        if "write1h" in merged:
            result["write1h"] = merged["write1h"]
        elif model_id.startswith("anthropic/"):
            result["write1h"] = result["in"] * 2
        return result

    # ---------- 成本公式 ----------

    def claude_cost(self, model, inp, out, cr, cw, cw5=None, cw1=None, web_searches=0,
                    fast=False, side_call=False):
        p = self.price(model)
        write1h = p.get("write1h", p["cache_write"])
        if cw5 is None and cw1 is None:
            write = cw / 1e6 * p["cache_write"]
        else:
            write = int(cw5 or 0) / 1e6 * p["cache_write"] + int(cw1 or 0) / 1e6 * write1h
        cost = inp / 1e6 * p["in"] + out / 1e6 * p["out"] + cr / 1e6 * p["cache_read"] + write
        tier = data.CLAUDE_LONG_PROMPT_TIERS.get(self.resolve(model))
        if tier and not side_call and inp + cr + cw > tier[0]:
            cost *= tier[1]
        if fast:
            cost *= data.CLAUDE_FAST_MULTIPLIERS.get(self.identity(model), 1.0)
        return cost + int(web_searches or 0) * data.CLAUDE_WEB_SEARCH_USD

    def grok_long_prompt_factor(self, model, prompt_tokens):
        """xAI 单次请求提示达到门槛时整次的价格倍数；没有这一档的型号、没达到门槛都是 1。"""
        tier = data.GROK_LONG_PROMPT_TIERS.get(self.pricing_id(model))
        return tier[1] if tier and prompt_tokens >= tier[0] else 1.0

    def has_long_prompt_tier(self, model):
        return self.resolve(model) in data.CLAUDE_LONG_PROMPT_TIERS

    def codex_price_model(self, model):
        """Codex 一个模型实际按哪个价计：Reserve 按 Luna；没有公开价的按 gpt-5.5 估。"""
        if is_reserve_model(model):
            return RESERVE_PRICE_MODEL
        return model if self.pricing_id(model) is not None else CODEX_FALLBACK_PRICE_MODEL

    def codex_cost(self, model, inp, cached, out, tier=None):
        """inp 含缓存部分；推理 token 已含在 out 里。tier 为 fast / ultrafast 且官方表有对应档位价时按档计价。"""
        normalized_tier = {"priority": "fast", "fast": "fast", "ultrafast": "ultrafast"}.get(
            (tier or "").strip().lower()) if isinstance(tier, str) else None
        key = ("codex_rates", model, normalized_tier)
        rates = self._memo.get(key)
        if rates is None:
            rates = self._memo[key] = self._codex_rates(model, normalized_tier)
        base, profile = rates
        if profile is not None:
            chosen = profile if inp > profile["threshold"] else base
            return ((inp - cached) * chosen["in"] + cached * chosen["cache_read"]
                    + out * chosen["out"]) / 1e6
        # 超过 272K 的长上下文：输入、缓存读 ×2，输出 ×1.5
        high = inp > CODEX_HIGH_CONTEXT
        input_rate = base["in"] * (2 if high else 1)
        cache_rate = base["cache_read"] * (2 if high else 1)
        output_rate = base["out"] * (1.5 if high else 1)
        return (inp - cached) / 1e6 * input_rate + cached / 1e6 * cache_rate + out / 1e6 * output_rate

    def _valid_long_context(self, profile):
        return (isinstance(profile, dict)
                and isinstance(profile.get("threshold"), int)
                and 0 < profile["threshold"] <= 10_000_000
                and all(valid_price(profile.get(k)) for k in ("in", "out", "cache_read")))

    def _codex_rates(self, model, tier=None):
        priced = self.codex_price_model(model)
        base = self.price(priced)
        price_id = self.pricing_id(priced)
        official_entry = self.official.get(price_id, {})
        custom_models = self.user_overrides.get("models")
        custom = custom_models.get(price_id) if isinstance(custom_models, dict) else None
        allow_official = custom is None or _shipped_default(price_id, custom)
        if tier and allow_official:
            tiers = official_entry.get("service_tiers")
            tier_entry = tiers.get(tier) if isinstance(tiers, dict) else None
            if (isinstance(tier_entry, dict)
                    and valid_price(tier_entry.get("in")) and tier_entry["in"] > 0
                    and valid_price(tier_entry.get("out")) and tier_entry["out"] > 0
                    and valid_price(tier_entry.get("cache_read"))):
                tier_profile = tier_entry.get("long_context")
                return tier_entry, (tier_profile if self._valid_long_context(tier_profile) else None)
        profile = official_entry.get("long_context")
        usable = allow_official and self._valid_long_context(profile)
        return base, (profile if usable else None)
