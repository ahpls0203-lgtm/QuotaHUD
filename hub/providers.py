"""仅通过官方后台命令读取订阅额度，两个来源互不阻塞。"""

import json
import math
import os
import shutil
import subprocess
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

USER_HOME = Path(os.environ.get("QUOTA_HUD_HOME") or os.path.expanduser("~"))
EXTRA_BIN_DIRS = [
    str(USER_HOME / ".local" / "bin"),
    str(USER_HOME / ".npm-global" / "bin"),
    str(USER_HOME / ".bun" / "bin"),
    str(USER_HOME / ".cargo" / "bin"),
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "/usr/bin",
]


def now_utc() -> datetime:
    return datetime.now(timezone.utc)


def iso_now() -> str:
    return now_utc().isoformat().replace("+00:00", "Z")


def parse_iso_ts(val: Any) -> Optional[datetime]:
    if not val:
        return None
    if isinstance(val, (int, float)):
        ts = float(val)
        if ts > 1e12:
            ts /= 1000.0
        try:
            return datetime.fromtimestamp(ts, tz=timezone.utc)
        except Exception:
            return None
    if isinstance(val, str):
        s = val.strip()
        if not s:
            return None
        try:
            if s.endswith("Z"):
                s = s[:-1] + "+00:00"
            dt = datetime.fromisoformat(s)
            if dt.tzinfo is None:
                dt = dt.replace(tzinfo=timezone.utc)
            return dt.astimezone(timezone.utc)
        except Exception:
            return None
    return None


def find_binary(name: str) -> Optional[str]:
    found = shutil.which(name)
    if found and os.access(found, os.X_OK):
        return found
    for d in EXTRA_BIN_DIRS:
        p = os.path.join(d, name)
        if os.path.isfile(p) and os.access(p, os.X_OK):
            return p
    return None


def _classify_remaining_pct(pct: Optional[float]) -> str:
    if pct is None:
        return "local_only"
    if pct <= 15.0:
        return "critical"
    if pct <= 35.0:
        return "warning"
    return "ok"


def _make_base(
    pid: str,
    name: str,
    short_name: str,
    tier: str,
    compliance_badge: str,
    source_note: str,
) -> Dict[str, Any]:
    return {
        "id": pid,
        "name": name,
        "short_name": short_name,
        "tier": tier,
        "status": "not_installed",
        "compliance_badge": compliance_badge,
        "strict_compliant": True,
        "source_note": source_note,
        "plan": None,
        "windows": [],
        "balance": None,
        "activity": None,
        "note": None,
        "updated_at": iso_now(),
    }


def _query_codex_app_server(codex_bin: str) -> Optional[Dict[str, Any]]:
    """通过官方 codex app-server 读取额度，失败时保留旧快照。"""
    import select

    proc = None
    try:
        proc = subprocess.Popen(
            [codex_bin, "app-server"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            bufsize=0,
        )
        init_req = (json.dumps({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {"clientInfo": {"name": "quota-hud", "version": "1.0.0"}},
        }) + "\n").encode("utf-8")
        inited_notif = (json.dumps({
            "jsonrpc": "2.0",
            "method": "initialized",
            "params": {},
        }) + "\n").encode("utf-8")
        rl_req = (json.dumps({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "account/rateLimits/read",
            "params": {},
        }) + "\n").encode("utf-8")
        assert proc.stdin is not None and proc.stdout is not None
        proc.stdin.write(init_req + inited_notif + rl_req)
        proc.stdin.flush()

        deadline = time.monotonic() + 8.0
        buf = b""
        result = None
        fd = proc.stdout.fileno()
        while time.monotonic() < deadline:
            rem = max(0.05, deadline - time.monotonic())
            ready, _, _ = select.select([fd], [], [], rem)
            if not ready:
                break
            chunk = os.read(fd, 4096)
            if not chunk:
                break
            buf += chunk
            while b"\n" in buf:
                raw_line, buf = buf.split(b"\n", 1)
                line = raw_line.decode("utf-8", errors="ignore").strip()
                if not line.startswith("{"):
                    continue
                try:
                    msg = json.loads(line)
                    if msg.get("id") == 2 and "result" in msg:
                        result = msg["result"]
                        break
                except Exception:
                    continue
            if result is not None:
                break
        return result
    except Exception:
        return None
    finally:
        if proc is not None:
            try:
                proc.terminate()
                proc.wait(timeout=0.5)
            except Exception:
                try:
                    proc.kill()
                    proc.wait(timeout=1)
                except Exception:
                    pass


def _pick_first_not_none(d: Dict[str, Any], *keys: str) -> Any:
    for k in keys:
        if k in d and d[k] is not None:
            return d[k]
    return None


def _short_group_name(raw: str) -> str:
    low = raw.lower()
    if "argon" in low:
        return "Gemini 4 Argon"
    if "carbon" in low:
        return "Gemini 4 Carbon"
    if "gemini" in low:
        return "Gemini"
    if "claude" in low or "gpt" in low or "3p" in low:
        return "Claude/GPT"
    return raw[:14]


def _short_window_name(raw: str) -> str:
    low = raw.lower()
    if "week" in low or "7d" in low or "7 day" in low:
        return "周限额"
    if "5" in low or "five" in low or "hour" in low or "5h" in low:
        return "5h 限额"
    return raw[:12]


def _apply_weekly_cap(group_windows: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    """逻辑约束：同模型池内若周限额已耗尽（<=0%），5h 限额同步封顶为 0% 并附带结构化原因。"""
    week_win = next((w for w in group_windows if w.get("kind") == "week"), None)
    if week_win is not None and float(week_win.get("remaining_pct", 100.0)) <= 0.0:
        for w in group_windows:
            if w.get("kind") == "h5" and float(w.get("remaining_pct", 0.0)) > 0.0:
                w["raw_remaining_pct"] = w["remaining_pct"]
                w["raw_reset_at"] = w.get("reset_at")
                w["remaining_pct"] = 0.0
                w["used_pct"] = 100.0
                w["reset_at"] = week_win.get("reset_at")
                w["capped_by_week"] = True
                w["cap_reason"] = "受周限额封顶"
    return group_windows


def _validated_number(value, upper):
    if type(value) not in (float, int, str):
        raise ValueError("额度类型异常")
    value = float(value)
    if not math.isfinite(value) or not 0 <= value <= upper:
        raise ValueError("额度范围异常")
    return value


def _extract_agy_grouped(data: Any) -> Tuple[Dict[str, List[Dict[str, Any]]], Optional[str]]:
    """解析 Antigravity 配额并按 gemini / claude 两个模型池拆组，自动应用周限额封顶逻辑。"""
    grouped: Dict[str, List[Dict[str, Any]]] = {"gemini": [], "claude": []}
    plan: Optional[str] = None
    if not isinstance(data, dict):
        return grouped, None

    candidates: List[Dict[str, Any]] = [data]
    for path in (
        ("command", "data"),
        ("command",),
        ("response",),
        ("data",),
        ("result",),
        ("quotaSummary",),
    ):
        cur: Any = data
        ok = True
        for seg in path:
            if isinstance(cur, dict) and isinstance(cur.get(seg), dict):
                cur = cur[seg]
            else:
                ok = False
                break
        if ok and isinstance(cur, dict):
            candidates.append(cur)

    for node in candidates:
        if not plan:
            p = _pick_first_not_none(node, "plan", "planName", "plan_name", "tier")
            if isinstance(p, str) and p.strip():
                plan = p.strip()
        us = node.get("userStatus")
        if not plan and isinstance(us, dict):
            p = _pick_first_not_none(us, "planName", "plan_name", "tier")
            if isinstance(p, str) and p.strip():
                plan = p.strip()

    groups = None
    for node in candidates:
        g = _pick_first_not_none(node, "groups", "quotaGroups", "quota_groups")
        if isinstance(g, list) and g:
            groups = g
            break

    if isinstance(groups, list):
        for g in groups:
            if not isinstance(g, dict):
                continue
            g_name_raw = str(_pick_first_not_none(g, "displayName", "display_name", "title", "name", "groupId", "id") or "模型池")
            g_low = g_name_raw.lower()
            is_claude = ("claude" in g_low or "gpt" in g_low or "3p" in g_low)
            pool_key = "claude" if is_claude else "gemini"
            g_short = _short_group_name(g_name_raw)
            buckets = _pick_first_not_none(g, "buckets", "windows", "limits")
            if not isinstance(buckets, list):
                continue
            local_wins: List[Dict[str, Any]] = []
            for b in buckets:
                if not isinstance(b, dict):
                    continue
                rem_pct: Optional[float] = None
                frac = _pick_first_not_none(b, "remaining_fraction", "remainingFraction")
                if frac is not None:
                    rem_pct = _validated_number(frac, 1) * 100.0
                else:
                    rp = _pick_first_not_none(b, "remaining_percent", "remainingPercent", "remaining_pct")
                    if rp is not None:
                        rem_pct = _validated_number(rp, 100)
                    else:
                        up = _pick_first_not_none(b, "used_percent", "usedPercent", "used_pct")
                        if up is not None:
                            rem_pct = 100.0 - _validated_number(up, 100)
                        else:
                            uf = _pick_first_not_none(b, "used_fraction", "usedFraction")
                            if uf is not None:
                                rem_pct = (1.0 - _validated_number(uf, 1)) * 100.0
                if rem_pct is None:
                    raise ValueError("缺少额度读数")
                rem_f = round(rem_pct, 1)
                w_raw = str(_pick_first_not_none(b, "displayName", "display_name", "window", "label", "bucketId", "bucket_id") or "配额")
                w_short = _short_window_name(w_raw)
                kind = "week" if w_short == "周限额" else ("h5" if w_short == "5h 限额" else "other")
                # 卡片已按模型分拆，常规组只显示简洁窗口名；Argon/Carbon 保留前缀
                label = w_short if g_short in ("Gemini", "Claude/GPT") else f"{g_short} · {w_short}"
                reset_raw = _pick_first_not_none(b, "reset_time", "resetTime", "resetAt", "resets_at", "reset_at")
                reset_dt = parse_iso_ts(reset_raw) if rem_f < 100.0 else None
                local_wins.append({
                    "label": label,
                    "kind": kind,
                    "remaining_pct": rem_f,
                    "used_pct": round(100.0 - rem_f, 1),
                    "reset_at": reset_dt.isoformat().replace("+00:00", "Z") if reset_dt else None,
                })
            # 排序：周限额在上，5h限额在下，并应用周限额封顶
            order_map = {"week": 0, "h5": 1, "other": 2}
            local_wins.sort(key=lambda x: order_map.get(x.get("kind", "other"), 2))
            _apply_weekly_cap(local_wins)
            grouped[pool_key].extend(local_wins)

    return grouped, plan


def _summarize_pool(wins: List[Dict[str, Any]]) -> Dict[str, Optional[float]]:
    week_pct: Optional[float] = None
    h5_pct: Optional[float] = None
    for w in wins:
        if w.get("kind") == "week" and week_pct is None:
            week_pct = float(w["remaining_pct"])
        elif w.get("kind") == "h5" and h5_pct is None:
            h5_pct = float(w["remaining_pct"])
    return {"week_pct": week_pct, "h5_pct": h5_pct}


def _parse_codex_rate_limits(rl):
    """只以明确的窗口时长判定类型，槽位顺序和套餐名都不可靠。"""
    if not isinstance(rl, dict):
        return [], None
    by_duration = {}
    for name in ("primary", "secondary"):
        window = rl.get(name)
        if window is None:
            continue
        if not isinstance(window, dict):
            raise ValueError("窗口格式异常")
        mins = _pick_first_not_none(window, "windowDurationMins", "window_minutes",
                                    "window_duration_mins", "windowMinutes")
        if mins is None:
            raise ValueError("未提供窗口时长")
        if isinstance(mins, str) and mins.isdecimal():
            mins = int(mins)
        if mins not in (300, 10080):
            continue
        used = _pick_first_not_none(window, "usedPercent", "used_percent")
        if type(used) not in (float, int) or not 0 <= used <= 100:
            raise ValueError("窗口额度无效")
        when = parse_iso_ts(_pick_first_not_none(window, "resetsAt", "resets_at"))
        by_duration[mins] = {
            "kind": "week" if mins == 10080 else "h5",
            "label": "周限额" if mins == 10080 else "5h 限额",
            "remaining_pct": round(100.0 - used, 1),
            "used_pct": round(used, 1),
            "reset_at": when.isoformat().replace("+00:00", "Z") if when else None,
        }
    return [by_duration[m] for m in (10080, 300) if m in by_duration], rl.get("planType") or rl.get("plan_type")


def collect_codex():
    exe = find_binary("codex")
    if not exe:
        raise RuntimeError("未检测到 Codex")
    result = _query_codex_app_server(exe)
    if not isinstance(result, dict):
        raise RuntimeError("未读取到 Codex 额度")
    by_id = result.get("rateLimitsByLimitId") or {}
    rl = by_id.get("codex") or result.get("rateLimits") or result.get("rate_limits")
    windows, plan = _parse_codex_rate_limits(rl)
    if not windows:
        raise RuntimeError("未返回已支持的窗口")
    item = _make_base("codex", "OpenAI Codex", "Codex", "subscription", "本地RPC", "codex app-server")
    item.update(plan=plan, windows=windows, status=_classify_remaining_pct(min(w["remaining_pct"] for w in windows)))
    return [item]


def collect_antigravity_split():
    exe = find_binary("agy")
    if not exe:
        raise RuntimeError("未检测到 agy")
    proc = subprocess.run([exe, "usage", "--json"], stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=18, check=True)
    payload = json.loads(proc.stdout)
    groups, plan = _extract_agy_grouped(payload)
    if not any(groups.values()):
        raise RuntimeError("未返回窗口")
    cards = []
    # 旧的只读 agy.json 接口保留源内双池，菜单和弹窗的数据单独按白名单输出。
    for kind, title in (("gemini", "Gemini"), ("claude", "Claude")):
        item = _make_base("antigravity_" + kind, "Antigravity · " + title, title,
                          "subscription", "官方CLI", "agy usage --json")
        windows = groups[kind]
        item.update(plan=plan, windows=windows,
                    status=_classify_remaining_pct(min((w["remaining_pct"] for w in windows), default=None)))
        if not windows:
            item["note"] = "当前未返回该模型池配额窗口"
        cards.append(item)
    return cards
