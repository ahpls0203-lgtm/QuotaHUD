"""QuotaHUD 本地服务。按需异步采集，访问不会打开任何客户端窗口。"""
import json
import os
import sys
import signal
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse

sys.path.insert(0, str(Path(__file__).resolve().parent))
import providers as p
from activity import Activity

PORT = int(os.environ.get("QUOTA_HUD_PORT", "8148"))
ROOT = Path(__file__).resolve().parent.parent
SERVICE_VERSION = "3.1.0"
LOCK = threading.Lock()
POOL = ThreadPoolExecutor(max_workers=3, thread_name_prefix="QuotaHUD")
HOME = p.USER_HOME
AGY_DIRS = [HOME / ".gemini" / name / "conversations" for name in ("antigravity", "antigravity-cli")]
CODEX_DIR = Path(os.environ.get("CODEX_HOME") or HOME / ".codex") / "sessions"


class Source:
    """每个来源只允许一个并发请求。失败保留上次完整结果，单独标明过期。"""
    def __init__(self, read, ttl):
        self.read, self.ttl = read, ttl
        self.data = None
        self.future = None
        self.failed = False
        self.next_time = 0
        self.last_success = 0

    def request(self, force=False):
        with LOCK:
            if self.future and not self.future.done():
                return self.future
            if force or time.monotonic() >= self.next_time:
                self.future = POOL.submit(self.run)
            return self.future

    def run(self):
        try:
            result = self.read()
        except Exception:
            with LOCK:
                self.failed = True
                self.next_time = time.monotonic() + 12
            return
        with LOCK:
            self.data = result
            self.failed = False
            self.last_success = time.monotonic()
            self.next_time = self.last_success + self.ttl


# 空闲时复用五分钟内的结果。有本机用量变化时，在一分钟节流后提前查额度。
agy = Source(p.collect_antigravity_split, 300)
codex = Source(p.collect_codex, 60)
agy_usage = Activity()
codex_usage = Activity(HOME / "Library/Caches/local.legion.quotahud/usage-v1.sqlite",
                       background_links=True)


def scan_agy():
    fresh = agy_usage.read(AGY_DIRS, "agy")
    with LOCK:
        if fresh and local_agy.data and fresh != local_agy.data and not agy.failed:
            agy.next_time = min(agy.next_time, agy.last_success + 60)
    return fresh


local_agy = Source(scan_agy, 12)
local_codex = Source(lambda: codex_usage.read([CODEX_DIR, CODEX_DIR.parent / "archived_sessions"], "codex"), 12)


def _card(source, idx, key, title, stats):
    if source.data:
        card = dict(source.data[idx])
    else:
        card = p._make_base(key, title, title, "subscription", "", "")
        card.update(status="error" if source.failed else "loading", updated_at=None)
    card["stale"] = source.failed
    card["activity"] = stats.data if stats and not stats.failed else None
    if card["stale"]:
        card["note"] = "暂时无法读取额度" if not card["windows"] else "更新失败，保留上次额度"
    return card


def snapshot(legacy=False, force=False):
    sources = [agy, local_agy] if legacy else [agy, codex, local_agy, local_codex]
    futures = [src.request(force) for src in sources]
    deadline = time.monotonic() + (22 if force or legacy else 0.15)
    for job in futures:
        try:
            job.result(timeout=max(0, deadline - time.monotonic()))
        except TimeoutError:
            break
    with LOCK:
        gem = _card(agy, 0, "antigravity_gemini", "Gemini", local_agy)
        second = (_card(agy, 1, "antigravity_claude", "Claude", None) if legacy
                  else _card(codex, 0, "codex", "Codex", local_codex))
        pending = any(not job.done() for job in futures)
    cards = [gem, second]
    values = [(w["remaining_pct"], c["short_name"]) for c in cards for w in c["windows"]]
    low, name = min(values, default=(None, None))
    data = {
        "generated_at": p.iso_now(), "compliance_mode": "strict",
        "refresh_interval_sec": 15, "pending": pending,
        "agy_bar": {"gemini": p._summarize_pool(gem["windows"])},
        "providers": cards,
        "summary": {
            "total": len(cards), "active": sum(bool(c["windows"]) for c in cards),
            "warning": sum(c["status"] in ("warning", "critical") for c in cards),
            "critical": sum(c["status"] == "critical" for c in cards),
            "min_remaining_pct": low, "min_provider": name,
        },
    }
    if legacy:
        data["agy_bar"]["claude"] = p._summarize_pool(second["windows"])
        if gem.get("updated_at"):
            data["generated_at"] = gem["updated_at"]
    else:
        data["codex_bar"] = p._summarize_pool(second["windows"])
    return data


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send_json(self, payload, status=200):
        raw = json.dumps(payload, ensure_ascii=False, allow_nan=False).encode()
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(raw)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        path = urlparse(self.path).path
        if path == "/health":
            self.send_json(dict(ok=True, service="quota-hud", version=SERVICE_VERSION,
                                pid=os.getpid(), port=PORT, root=str(ROOT)))
        elif path in ("/api/agy.json", "/api/quota.json"):
            self.send_json(snapshot(legacy=path == "/api/agy.json"))
        else:
            self.send_json({"error": "not_found"}, 404)

    def do_POST(self):
        path = urlparse(self.path).path
        if path in ("/api/agy/refresh", "/api/refresh"):
            self.send_json(snapshot(legacy=path == "/api/agy/refresh", force=True))
        else:
            self.send_json({"error": "not_found"}, 404)


def main():
    with ThreadingHTTPServer(("127.0.0.1", PORT), Handler) as server:
        def stop(*_):
            threading.Thread(target=server.shutdown, daemon=True).start()
        signal.signal(signal.SIGTERM, stop)
        for src in (agy, codex, local_agy, local_codex):
            src.request()
        server.serve_forever(poll_interval=0.2)


if __name__ == "__main__":
    main()
