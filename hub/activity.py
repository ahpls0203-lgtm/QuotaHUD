"""只统计本机用量事件，归档索引不保存文件名或原始会话标识。会话正文、工具结果和账号信息不参与统计。"""

import json
import hashlib
import sqlite3
import stat as filemode
import threading
import queue
import time
from dataclasses import dataclass, field
from datetime import datetime, time as midnight, timedelta
from pathlib import Path


def _fields(blob, wanted):
    """从反重力步骤元数据中只取指定的整数与嵌套记录，忽略未用字段。"""
    b = memoryview(blob)
    index = 0

    def varint():
        nonlocal index
        number = 0
        for shift in range(0, 70, 7):
            part = b[index]
            index += 1
            number |= (part & 127) << shift
            if part < 128:
                return number
        raise ValueError("元数据格式异常")

    result = {}
    while index < len(b):
        key, wire = divmod(varint(), 8)
        if wire == 0:
            value = varint()
        elif wire == 2:
            size = varint()
            value = b[index:index + size]
            index += size
        elif wire in (1, 5):
            index += 8 if wire == 1 else 4
            value = None
        else:
            raise ValueError("不支持的元数据")
        if index > len(b):
            raise ValueError("元数据未写完")
        if key in wanted:
            result[key] = value
    return result


def _count(v):
    return v if type(v) is int and v >= 0 else None


def agy_event(blob):
    outer = _fields(blob, {1, 9})
    if 9 not in outer:
        return None
    usage = _fields(outer[9], {1, 2, 3, 5})
    # 输出已包含推理，缓存读另计。每个步骤只记一次。
    parts = [_count(usage.get(k, 0)) for k in (2, 3, 5)]
    if None in parts or not sum(parts):
        return None
    ts = _fields(outer[1], {1, 2})
    sec, ns = ts[1], ts.get(2, 0)
    if not isinstance(sec, int) or not 0 <= ns < 10**9:
        raise ValueError("时间戳无效")
    return (sec + ns / 1e9, (sec, ns, *parts), sum(parts))


@dataclass
class Record:
    stamp: tuple
    session: str
    position: int = 0
    total: int = 0
    events: list = field(default_factory=list)
    partial: bool = False
    archive_id: str = ""


def _read_agy(path, stamp):
    r = Record(stamp, path.stem)
    # 无 WAL 时直接读取主文件，避免创建旁路文件；有活动 WAL 时使用一致快照。
    mode = "?mode=ro" if stamp[-1] else "?mode=ro&immutable=1"
    db = sqlite3.connect(path.as_uri() + mode, uri=True, timeout=0.15)
    try:
        db.execute("PRAGMA query_only=ON")
        for (blob,) in db.execute("SELECT metadata FROM steps WHERE metadata IS NOT NULL"):
            try:
                event = agy_event(blob)
                if event:
                    r.events.append(event)
            except (KeyError, IndexError, TypeError, ValueError):
                r.partial = True
    finally:
        db.close()
    return r


def _codex_event(r, obj):
    payload = obj.get("payload") or {}
    if obj.get("type") == "session_meta":
        if not r.events and r.position == 0:
            r.session = str(payload.get("id") or payload.get("session_id") or r.session)
        return
    if payload.get("type") != "token_count":
        return
    info = payload.get("info") or {}
    total = _count((info.get("total_token_usage") or {}).get("total_tokens"))
    last = _count((info.get("last_token_usage") or {}).get("total_tokens"))
    if (not total and not last) or total == 0:
        return
    raw = obj.get("timestamp")
    if isinstance(raw, str):
        ts = datetime.fromisoformat(raw.replace("Z", "+00:00")).timestamp()
    else:
        ts = float(raw)
        if ts > 10**12:
            ts /= 1000
    if total is not None:
        # 速率快照可能重复携带上次用量。跨日只计增量，派生会话不继承旧总量。
        if total == r.total:
            return
        delta = total - r.total if total > r.total else total
        r.total = total
        amount = min(delta, last) if last else delta
    else:
        amount = last
    if amount:
        r.events.append((ts, total, amount))


def _anonymous(value):
    return hashlib.sha256(str(value).encode()).hexdigest()


def _read_codex(path, stamp, old):
    append = old and old.position > 0 and stamp[0] == old.stamp[0] and stamp[1] > old.stamp[1]
    if append:
        r = Record(stamp, old.session, old.position, old.total, old.events.copy(), old.partial)
    else:
        r = Record(stamp, path.stem)
    with path.open("rb", buffering=256 * 1024) as stream:
        stream.seek(r.position)
        while True:
            line = stream.readline(262144)
            if not line:
                break
            header = line[:512]
            use = b'"token_count"' in header or b'"session_meta"' in header
            size = len(line)
            # 大型工具输出逐块跳过，避免瞬间分配几十 MB。
            tail = line
            while len(tail) == 262144 and not tail.endswith(b"\n"):
                tail = stream.readline(262144)
                size += len(tail)
                if use:
                    line += tail
            if use:
                try:
                    _codex_event(r, json.loads(line))
                except (ValueError, TypeError, AttributeError, OverflowError, OSError):
                    if not line.endswith(b"\n"):
                        break
                    r.partial = True
            elif not tail.endswith(b"\n"):
                break
            elif not header.lstrip().startswith(b"{"):
                r.partial = True
            r.position += size
    if not append:
        r.session = _anonymous(r.session)
    return r


class Activity:
    def __init__(self, cache=None, background_links=False):
        self.files = {}
        self.cache = cache
        self.db = None
        self.sums = {}
        self.background_links = background_links
        self.link_worker = None
        self.link_results = queue.SimpleQueue()

    def _load_links(self, jobs):
        # 外置盘可能长时间等待挂载或系统授权，不能阻塞本机计数和服务退出。
        for path, stamp, identity in jobs:
            try:
                record = _read_codex(path, stamp, None)
            except (OSError, ValueError):
                continue
            self.link_results.put((identity, record))

    def _index(self):
        if self.db is None and self.cache:
            self.cache.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            self.db = sqlite3.connect(self.cache, timeout=0.3, check_same_thread=False,
                                      isolation_level=None)
            self.db.execute("CREATE TABLE IF NOT EXISTS usage (id TEXT PRIMARY KEY, counters TEXT)")
        return self.db

    def _archived(self, path, stamp, identity, ready, jobs):
        # 逐条解析累计值，包括同一天中途回落后又增长的情况。索引只复用未变的文件。
        db = None
        try:
            db = self._index()
            row = db.execute("SELECT counters FROM usage WHERE id=?", (identity,)).fetchone() if db else None
            if row:
                session, total, _ = json.loads(row[0])
                return Record(stamp, session, stamp[1], total, archive_id=identity)
        except (OSError, sqlite3.Error, ValueError, TypeError):
            pass
        if self.background_links and path.is_symlink():
            record = ready.get(identity)
            if record is None:
                jobs.append((path, stamp, identity))
                return None
        else:
            record = _read_codex(path, stamp, None)
        if db and not record.partial and record.position == stamp[1]:
            try:
                counters = json.dumps([record.session, record.total, record.events], separators=(",", ":"))
                db.execute("INSERT OR REPLACE INTO usage VALUES (?, ?)", (identity, counters))
                record.archive_id = identity
            except sqlite3.Error:
                pass
        return record

    def read(self, roots, source, now=None):
        now = time.time() if now is None else now
        date = datetime.fromtimestamp(now).date()
        start = datetime.combine(date, midnight()).timestamp()
        week = datetime.combine(date - timedelta(days=6), midnight()).timestamp()
        latest = {}
        fingerprints = set()
        jobs, ready = [], {}
        idle = not self.link_worker or not self.link_worker.is_alive()
        while not self.link_results.empty():
            identity, record = self.link_results.get()
            ready[identity] = record
        partial = False
        codex = source == "codex"
        for root in roots:
            paths = root.rglob("*.jsonl") if codex else root.glob("*.db")
            for path in paths:
                try:
                    stat = path.stat()
                    if not filemode.S_ISREG(stat.st_mode):
                        partial = True
                        continue
                    wal = None
                    if not codex:
                        try:
                            side = Path(str(path) + "-wal").stat()
                            if side.st_size:
                                wal = (side.st_size, side.st_mtime_ns)
                        except FileNotFoundError:
                            pass
                    stamp = (stat.st_ino, stat.st_size, stat.st_mtime_ns, wal)
                    archived = codex and self.cache and root.name == "archived_sessions"
                    if archived:
                        identity = _anonymous((stat.st_dev, stamp, stat.st_ctime_ns))
                        fingerprints.add(identity)
                    old = self.files.get(path)
                    if not old or old.stamp != stamp:
                        if archived:
                            old = self._archived(path, stamp, identity, ready, jobs)
                            if old is None:
                                partial = True
                                continue
                        elif codex:
                            old = _read_codex(path, stamp, old)
                        else:
                            old = _read_agy(path, stamp)
                    if archived and old.archive_id:
                        old.events = []
                    latest[path] = old
                    partial |= old.partial
                except (OSError, sqlite3.Error, ValueError):
                    partial = True
        if jobs and idle:
            self.link_worker = threading.Thread(target=self._load_links, args=(jobs,), daemon=True)
            self.link_worker.start()
        if self.db and not partial and fingerprints != getattr(self, "indexed", None):
            try:
                gone = [(i,) for i, in self.db.execute("SELECT id FROM usage") if i not in fingerprints]
                self.db.executemany("DELETE FROM usage WHERE id=?", gone)
                self.indexed = fingerprints
            except sqlite3.Error:
                pass
        self.files = latest
        groups = {}
        for record in latest.values():
            groups.setdefault(record.session, []).append(record)

        # 以会话为单位去重。内存只保留归档汇总，跨日或文件变化才重新计数。
        sums = {}
        today = total = sessions = last = 0
        for session, records in groups.items():
            signature = (week, start, tuple((r.stamp, r.archive_id) for r in records))
            cached = self.sums.get(session)
            if cached and cached[0] == signature and cached[1] <= now < cached[2]:
                _, high, future, daily, subtotal = cached
            else:
                seen = set()
                high = daily = subtotal = 0
                future = float("inf")
                for r in records:
                    events = r.events
                    if r.archive_id:
                        row = self.db.execute("SELECT counters FROM usage WHERE id=?", (r.archive_id,)).fetchone()
                        if not row:
                            self.files.clear()
                            raise ValueError("归档索引已变更")
                        events = json.loads(row[0])[2]
                    for ts, key, amount in events:
                        if ts > now:
                            future = min(ts, future)
                            continue
                        if not 0 < ts:
                            continue
                        high = max(high, ts)
                        ident = (ts, key, amount)
                        if ts < week or ident in seen:
                            continue
                        seen.add(ident)
                        subtotal += amount
                        if ts >= start:
                            daily += amount
            sums[session] = (signature, high, future, daily, subtotal)
            today += daily
            total += subtotal
            sessions += int(subtotal > 0)
            last = max(last, high)
        self.sums = sums
        if not last:
            return None
        return dict(today_tokens=today, week_tokens=total, sessions_7d=sessions,
                    partial=partial)
