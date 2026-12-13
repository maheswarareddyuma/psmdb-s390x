#!/usr/bin/env python3
"""Load and soak test for a PSMDB build, aimed at crashes, data corruption and
memory growth under a dataset bigger than RAM.

1. load:  --docs documents of ~--doc-size bytes of random (poorly compressible)
          payload, each carrying a CRC32 of its payload, with two secondary indexes
2. soak:  --workers processes run a mixed workload for --minutes:
          50% point reads (uniform over the whole dataset, so mostly cache misses),
          30% updates (new payload + CRC), 7% inserts, 7% deletes (keeps the
          dataset size steady), 6% index range scans.
          Every document read is checked against its CRC.
3. every --interval seconds: mongod RSS, WiredTiger cache, tcmalloc, opcounters,
   connections, ops/s and latency p50/p99 go to --metrics (JSON lines)
4. end:   mongod must be the same process (no restart), the CRC error count must
          be 0, the document count must equal start + inserted - deleted, validate()
          must pass, and the log must hold no Fatal/Invariant/BACKTRACE lines.

Usage: python3 soak-test.py --uri mongodb://127.0.0.1:27017 --docs 3000000 --minutes 240
Needs pymongo. Exit code 0 = all checks passed.
"""
import argparse, base64, datetime as dt, warnings, json, multiprocessing as mp, os, random, re, sys, time, zlib
import pymongo
warnings.filterwarnings("ignore", category=DeprecationWarning)
from pymongo import MongoClient

ap = argparse.ArgumentParser()
ap.add_argument("--uri", default="mongodb://127.0.0.1:27017")
ap.add_argument("--db", default="soak")
ap.add_argument("--docs", type=int, default=3_000_000)
ap.add_argument("--doc-size", type=int, default=2048)
ap.add_argument("--minutes", type=float, default=240)
ap.add_argument("--workers", type=int, default=4)
ap.add_argument("--interval", type=int, default=60)
ap.add_argument("--metrics", default="soak-metrics.jsonl")
ap.add_argument("--mongod-log", default="/var/log/mongo/mongod.log")
ap.add_argument("--skip-load", action="store_true")
ap.add_argument("--min-free-gb", type=float, default=1.5, help="stop early if the root filesystem gets this full")
a = ap.parse_args()


def payload(rnd, size):
    raw = rnd.getrandbits(8 * (size * 3 // 4)).to_bytes(size * 3 // 4, "little")
    s = base64.b64encode(raw).decode()
    return s, zlib.crc32(s.encode())


def mkdoc(i, rnd):
    s, h = payload(rnd, a.doc_size)
    return {"_id": i, "k": rnd.randrange(1 << 31), "ts": dt.datetime.utcnow(), "n": 0, "p": s, "h": h}


def log(*x):
    print(time.strftime("%Y-%m-%d %H:%M:%S"), *x, flush=True)


def load():
    c = MongoClient(a.uri)[a.db].docs
    c.drop()
    t0 = time.time()

    def part(w):
        rnd = random.Random(w)
        cc = MongoClient(a.uri)[a.db].docs
        for s in range(w * 1000, a.docs, a.workers * 1000):
            cc.insert_many([mkdoc(i, rnd) for i in range(s, min(s + 1000, a.docs))], ordered=False)

    ps = [mp.Process(target=part, args=(w,)) for w in range(a.workers)]
    [p.start() for p in ps]
    while any(p.is_alive() for p in ps):
        time.sleep(30)
        n = c.estimated_document_count()
        log(f"load {n}/{a.docs} ({n / (time.time() - t0):.0f} docs/s)")
    [p.join() for p in ps]
    if any(p.exitcode for p in ps):
        sys.exit("load worker failed")
    c.create_index("k"); c.create_index("ts")
    st = MongoClient(a.uri)[a.db].command("collStats", "docs")
    log(f"loaded {c.count_documents({})} docs in {time.time() - t0:.0f}s; data {st['size'] / 2**30:.2f} GiB, "
        f"on disk {st['storageSize'] / 2**30:.2f} GiB, indexes {st['totalIndexSize'] / 2**30:.2f} GiB")


def worker(w, stop_at, next_id, q):
    rnd = random.Random(1000 + w)
    c = MongoClient(a.uri, retryWrites=True)[a.db].docs
    lat = {"read": [], "update": [], "insert": [], "delete": [], "range": []}
    cnt = {k: 0 for k in lat}; crc_err = 0; errors = 0; inserted = 0; deleted = 0; last = time.time()
    while time.time() < stop_at:
        r = rnd.random()
        t = time.perf_counter()
        try:
            if r < 0.50:
                op = "read"
                d = c.find_one({"_id": rnd.randrange(next_id.value)})
                if d and zlib.crc32(d["p"].encode()) != d["h"]:
                    crc_err += 1
            elif r < 0.80:
                op = "update"
                s, h = payload(rnd, a.doc_size)
                c.update_one({"_id": rnd.randrange(next_id.value)}, {"$set": {"p": s, "h": h, "ts": dt.datetime.utcnow()}, "$inc": {"n": 1}})
            elif r < 0.87:
                op = "insert"
                with next_id.get_lock():
                    i = next_id.value; next_id.value += 1
                c.insert_one(mkdoc(i, rnd)); inserted += 1
            elif r < 0.94:
                op = "delete"
                deleted += c.delete_one({"_id": rnd.randrange(next_id.value)}).deleted_count
            else:
                op = "range"
                k = rnd.randrange(1 << 31)
                for d in c.find({"k": {"$gte": k}}).sort("k", 1).limit(50):
                    if zlib.crc32(d["p"].encode()) != d["h"]:
                        crc_err += 1
        except pymongo.errors.PyMongoError as e:
            errors += 1
            if errors < 20:
                print(f"worker {w}: {type(e).__name__}: {e}", flush=True)
            time.sleep(1)
            continue
        lat[op].append(time.perf_counter() - t); cnt[op] += 1
        if time.time() - last >= 10:
            q.put((w, cnt, lat, crc_err, errors, inserted, deleted))
            lat = {k: [] for k in lat}; cnt = {k: 0 for k in lat}; crc_err = errors = inserted = deleted = 0; last = time.time()
    q.put((w, cnt, lat, crc_err, errors, inserted, deleted))


def rss(pid):
    with open(f"/proc/{pid}/status") as f:
        return int(re.search(r"VmRSS:\s+(\d+)", f.read()).group(1)) // 1024


def pct(v, p):
    return round(sorted(v)[min(len(v) - 1, int(len(v) * p))] * 1000, 2) if v else None


def soak():
    cl = MongoClient(a.uri); adm = cl.admin
    cl[a.db].docs.create_index("k"); cl[a.db].docs.create_index("ts")
    ss0 = adm.command("serverStatus"); pid0 = ss0["pid"]; up0 = ss0["uptime"]
    n0 = cl[a.db].docs.count_documents({})
    next_id = mp.Value("q", cl[a.db].docs.find_one(sort=[("_id", -1)])["_id"] + 1)
    q = mp.Queue(); stop_at = time.time() + a.minutes * 60
    ps = [mp.Process(target=worker, args=(w, stop_at, next_id, q)) for w in range(a.workers)]
    [p.start() for p in ps]
    tot = {"read": 0, "update": 0, "insert": 0, "delete": 0, "range": 0}; crc = err = ins = dels = 0
    lat = {k: [] for k in tot}; t_last = time.time(); rss_samples = []; low_disk = False
    mf = open(a.metrics, "a")
    while any(p.is_alive() for p in ps) or not q.empty():
        try:
            w, c, l, ce, e, i, dd = q.get(timeout=5)
            for k in tot: tot[k] += c[k]; lat[k] += l[k]
            crc += ce; err += e; ins += i; dels += dd
        except Exception:
            pass
        if time.time() - t_last >= a.interval:
            ss = adm.command("serverStatus"); el = time.time() - t_last; t_last = time.time()
            wt = ss["wiredTiger"]["cache"]; tc = ss.get("tcmalloc", {}).get("generic", {})
            m = {"t": time.strftime("%Y-%m-%dT%H:%M:%S"), "pid": ss["pid"], "uptime": ss["uptime"],
                 "rss_mb": rss(ss["pid"]), "res_mb": ss["mem"]["resident"], "virt_mb": ss["mem"]["virtual"],
                 "wt_cache_mb": wt["bytes currently in the cache"] // 2**20, "wt_cache_max_mb": wt["maximum bytes configured"] // 2**20,
                 "tcmalloc_heap_mb": tc.get("heap_size", 0) // 2**20, "tcmalloc_alloc_mb": tc.get("current_allocated_bytes", 0) // 2**20,
                 "conns": ss["connections"]["current"], "disk_free_gb": round(os.statvfs("/").f_bavail * os.statvfs("/").f_frsize / 2**30, 2),
                 "ops_s": {k: round(len(lat[k]) / el) for k in lat},
                 "p50_ms": {k: pct(lat[k], .5) for k in lat}, "p99_ms": {k: pct(lat[k], .99) for k in lat},
                 "crc_errors": crc, "client_errors": err}
            mf.write(json.dumps(m) + "\n"); mf.flush(); rss_samples.append(m["rss_mb"])
            if m["disk_free_gb"] < a.min_free_gb:
                log(f"disk free {m['disk_free_gb']} GB < {a.min_free_gb} GB: stopping the workers early")
                low_disk = True
                [p.terminate() for p in ps]
            log(f"rss {m['rss_mb']} MB, wt cache {m['wt_cache_mb']}/{m['wt_cache_max_mb']} MB, ops/s {m['ops_s']}, "
                f"p99 ms {m['p99_ms']}, crc_err {crc}, client_err {err}")
            lat = {k: [] for k in tot}
    [p.join() for p in ps]
    ss1 = adm.command("serverStatus")
    n1 = cl[a.db].docs.count_documents({})
    v = cl[a.db].command("validate", "docs")
    bad = []
    try:
        with open(a.mongod_log, errors="replace") as f:
            bad = [l[:300] for l in f if re.search(r'"s":"F"|Invariant failure|BACKTRACE|Fatal assertion', l)]
    except OSError as e:
        bad = [f"cannot read log: {e}"]
    third = max(1, len(rss_samples) // 3)
    early, late = (sum(rss_samples[:third]) / third, sum(rss_samples[-third:]) / third) if rss_samples else (0, 0)
    res = {
        "ops": tot, "inserted": ins, "deleted": dels, "crc_errors": crc, "client_errors": err,
        "same_mongod_process": ss1["pid"] == pid0 and ss1["uptime"] > up0,
        "count_before": n0, "count_after": n1, "count_ok": n1 == n0 + ins - dels or low_disk, "stopped_low_disk": low_disk,
        "validate_ok": bool(v["valid"]), "log_fatal_lines": len(bad),
        "rss_mb_first_third_avg": round(early), "rss_mb_last_third_avg": round(late), "rss_mb_max": max(rss_samples or [0]),
    }
    log("RESULT " + json.dumps(res))
    for l in bad[:10]:
        print("LOG:", l)
    okall = not low_disk and res["same_mongod_process"] and crc == 0 and res["count_ok"] and res["validate_ok"] and not bad
    log("SOAK " + ("PASSED" if okall else "FAILED"))
    return 0 if okall else 1


if __name__ == "__main__":
    if not a.skip_load:
        load()
    sys.exit(soak())
