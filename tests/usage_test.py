"""离线回归，仅使用临时目录和模拟额度。"""
import json
import sqlite3
import sys
import tempfile
import unittest
from datetime import datetime, timedelta
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "hub"))
from activity import Activity
from providers import _parse_codex_rate_limits, _extract_agy_grouped
import server


class QuotaTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.now = datetime.now().replace(hour=12, minute=0, second=0)
        self.a = Activity()

    def stats(self, source="codex"):
        return self.a.read([self.root], source, self.now.timestamp())

    def append(self, name, delta, total, last):
        with (self.root / (name + ".jsonl")).open("a") as f:
            event = {"timestamp": (self.now - timedelta(hours=delta)).isoformat(),
                     "type": "event_msg", "payload": {"type": "token_count", "info": {
                        "total_token_usage": {"total_tokens": total},
                        "last_token_usage": {"total_tokens": last}}}}
            f.write(json.dumps(event) + "\n")

    def test_period(self):
        self.append('a', 192, 1000, 1000)
        self.append('a', 24, 1125, 125)
        self.append('a', 2, 1145, 20)
        self.append('a', 1, 1145, 20)
        self.assertEqual(self.stats()['today_tokens'], 20)
        self.assertEqual(self.stats()['week_tokens'], 145)
        self.append('a', 0, 1175, 30)
        self.assertEqual(self.stats()['today_tokens'], 50)
        self.assertEqual(self.stats()['sessions_7d'], 1)

    def test_empty_and_truncate(self):
        self.assertIsNone(self.stats())
        self.append('x', 1, 12345, 14)
        self.assertEqual(self.stats()['today_tokens'], 14)
        (self.root / 'x.jsonl').write_bytes(b'')
        self.assertIsNone(self.stats())
        self.append('x', 1, 6, 6)
        self.assertEqual(self.stats()['week_tokens'], 6)

    def test_large_archive_across_midnight(self):
        self.root = self.root / "archived_sessions"
        self.root.mkdir()
        self.append("arch", 192, 1000, 12)
        with (self.root / "arch.jsonl").open("a") as fp:
            fp.write(json.dumps({"data":"x"*1200000})+"\n")
        self.append("arch", 36, 1350, 350)
        self.append("arch", 1, 1560, 210)
        self.assertEqual(self.stats()["week_tokens"], 560)
        self.assertEqual(self.stats()["today_tokens"], 210)
        self.assertEqual(self.stats()["sessions_7d"],1)

    def test_archive_overlap_reset_cache(self):
        active = self.root / "sessions"
        archive = self.root / "archived_sessions"
        cache = self.root / "cache" / "usage.sqlite"
        active.mkdir()
        archive.mkdir()
        self.root = active
        self.append("a", 18, 45, 45)
        with (active / "a.jsonl").open("a") as f:
            f.write(json.dumps({"data": "x" * 1200000}) + "\n")
        self.append("a", 3, 130, 85)
        self.append("a", 2, 14, 14)
        self.append("a", 1, 180, 166)
        (archive / "a.jsonl").write_bytes((active / "a.jsonl").read_bytes())
        def check(reader, today):
            data = reader.read([active, archive], "codex", self.now.timestamp())
            self.assertEqual((data["today_tokens"], data["week_tokens"], data["sessions_7d"]),
                             (today, today + 45, 1))
            self.assertFalse(data["partial"])
        for _ in range(2):
            reader = Activity(cache)
            check(reader, 265)
            check(reader, 265)
            reader.db.close()
        (active / "a.jsonl").unlink()
        reader = Activity(cache)
        check(reader, 265)
        self.root = archive
        self.append("a", 0, 190, 10)
        check(reader, 275)
        reader.db.close()

    def test_slow_external_archive(self):
        self.assertTrue(server.codex_usage.background_links)
        import activity
        import threading
        from unittest.mock import patch
        archive = self.root / "archived_sessions"
        active = self.root / "sessions"
        active.mkdir()
        archive.mkdir()
        self.append("linked", 1, 40, 40)
        (archive / "linked.jsonl").symlink_to(self.root / "linked.jsonl")
        self.root = active
        self.append("live", 1, 16, 16)
        gate = threading.Event()
        seen = threading.Event()
        read = activity._read_codex
        def slow(path, stamp, old):
            if path.is_symlink():
                seen.set()
                self.assertTrue(gate.wait(3))
            return read(path, stamp, old)
        a = Activity(active / "cache.sqlite", background_links=True)
        def scan():
            return a.read([active, archive], "codex", self.now.timestamp())
        with patch.object(activity, "_read_codex", slow):
            self.assertTrue(scan()["partial"])
            self.assertTrue(seen.wait(1))
            worker = a.link_worker
            self.append("live", 0, 21, 5)
            self.assertEqual(scan()["today_tokens"], 21)
            self.assertIs(a.link_worker, worker)
            gate.set()
            worker.join(2)
            self.assertFalse(worker.is_alive())
        result = scan()
        self.assertEqual(result["today_tokens"], 61)
        self.assertFalse(result["partial"])
        a.db.close()
        a = Activity(active / "cache.sqlite", background_links=True)
        self.assertEqual(scan(), result)
        self.assertIsNone(a.link_worker)
        a.db.close()

    def test_bad_quota_keeps_last_value(self):
        def read(value, name="remainingPercent"):
            group = {"name":"Gemini", "buckets":[{"label":"weekly", name:value}]}
            return _extract_agy_grouped({"groups":[group]})[0]["gemini"][0]["remaining_pct"]
        s = server.Source(lambda: read(30), 60)
        s.request().result()
        for name, val in [("remainingPercent", False), ("usedPercent", -1),
                          ("remainingFraction", 1.2), ("used_fraction", True),
                          ("remainingPercent", 101), ("remainingPercent", float("nan")),
                          ("remainingPercent", None)]:
            s.read = lambda: read(val, name)
            s.request(True).result()
            self.assertTrue(s.failed)
            self.assertEqual(s.data, 30)
        self.assertEqual(read(0), 0)
        self.assertEqual(read("0.5", "remainingFraction"), 50)

    def test_many_sessions(self):
        for i in range(85):
            self.append(str(i), 1, 11, 11)
        self.assertEqual(self.stats()['sessions_7d'], 85)
        self.assertEqual(self.stats()['today_tokens'], 935)

    def test_quotas(self):
        weekly = dict(windowDurationMins=10080, usedPercent=37)
        short = dict(window_minutes=300, used_percent=100)
        for a, b, expect in [(weekly,None,[63]),(short,weekly,[63,0]),(weekly,short,[63,0]),(None,weekly,[63])]:
            actual = _parse_codex_rate_limits(dict(primary=a,secondary=b))[0]
            self.assertEqual([w['remaining_pct'] for w in actual], expect)
            self.assertEqual(actual[0]['kind'], 'week')
        with self.assertRaises(ValueError):
            _parse_codex_rate_limits(dict(primary=weekly,secondary={'windowDurationMins':300}))

    def test_week_cap(self):
        groups = [{"name": key, "buckets": [
            {"label":"weekly", "remaining_pct": n},
            {"label":"5h", "remaining_pct":88}]} for key,n in [('Claude',50),('Gemini',0)]]
        g, _ = _extract_agy_grouped({"groups":groups})
        self.assertEqual(g["gemini"][1]["remaining_pct"],0)
        self.assertEqual(g["gemini"][1]["raw_remaining_pct"],88)
        self.assertEqual(g["claude"][1]["remaining_pct"],88)

    def test_ledger(self):
        def field(n, v):
            if isinstance(v, bytes):
                return bytes([n*8+2, len(v)])+v
            out = bytes([n*8])
            while v>127:
                out += bytes([(v&127)|128])
                v >>= 7
            return out+bytes([v])
        b = field(1,field(1,int(self.now.timestamp()))) + field(9,field(2,90)+field(3,50)+field(5,240)+field(9,20))
        db = sqlite3.connect(self.root/'a.db')
        db.execute('CREATE TABLE steps(metadata BLOB)')
        db.executemany('INSERT INTO steps VALUES(?)',[(b,),(b,),(b'\xff',)])
        db.commit()
        db.close()
        data = self.stats("agy")
        self.assertEqual(data['today_tokens'],380)
        self.assertEqual(data['sessions_7d'],1)
        self.assertTrue(data['partial'])

    def test_failure(self):
        def fault():
            raise TimeoutError
        s = server.Source(lambda: [1,2], 60)
        s.request().result()
        s.read = fault
        s.request(True).result()
        self.assertEqual(s.data,[1,2])
        self.assertTrue(s.failed)
        s.read = lambda:[1]
        s.request(True).result()
        self.assertEqual(s.data,[1])
        self.assertFalse(s.failed)


if __name__=="__main__":
    unittest.main()
