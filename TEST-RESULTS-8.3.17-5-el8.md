# Build and test results: Percona Server for MongoDB 8.3.17-5 on RHEL 8.10 s390x

**Complete, and validated for production use** (clean RPM install, mongosh, replica set, sharding, failover, backup/restore, big-endian checks, soak, see [Production validation](#production-validation-2026-12-12)). The server, `mongo` shell, mongosh and the el8 RPMs are built, and all 10 resmoke suites pass, including both `core` suites in fresh runs (4,400/4,400 and 4,406/4,406; see [Resmoke suites](#resmoke-suites)). Packages: [release `v8.3.17-5-el8`](https://github.com/maheswarareddyuma/psmdb-s390x/releases/tag/v8.3.17-5-el8).

## Environment

| | |
|---|---|
| Source | `psmdb-8.3.17-5` (git `f8ded539`) + [s390x patch](patches/psmdb-8.3.17-5-s390x.patch) (the 8.3.13-4 patch, applied unchanged) |
| Build | `build-psmdb.sh` (`TAG=psmdb-8.3.17-5 PY=python3.12`), `--config=psmdb_opt_release`, allocator `tcmalloc-gperf` |
| Toolchain | MongoDB v5 GCC 14 toolchain `rhel80-zseries` (picked automatically by Bazel), Bazel 7.5.0-mongo |
| Machine | 2 vCPU, 3.4 GB RAM + 16 GB swap, 50 GB disk |
| OS | RHEL 8.10, kernel 4.18.0-553.74.1.el8_10.s390x, OpenSSL 1.1.1k FIPS |
| Date | 2026-12-11 |

## Server build

`Build completed successfully, 10195 total actions` in 47,764 s (**13 h 16 min**), 0 errors. Bazel's `--config=local` overrode `JOBS=1`, so 2 jobs ran; peak swap use was about 2 GB.

```
db version v8.3.17-5
"gitVersion": "f8ded53966b12cc6630a387f33a48c908b918c5e",
"openSSLVersion": "OpenSSL 1.1.1k  FIPS 25 Mar 2021",
"perconaFeatures": [ "MemoryEngine", "HotBackup", "BackupCursorAggregationStage",
  "BackupCursorExtendAggregationStage", "AWSIAM", "Kerberos", "LDAP", "OIDC", "TDE",
  "FIPSMode", "FCBIS", "Auditing", "ProfilingRateLimit", "LogRedaction", "ngram" ],
"allocator": "tcmalloc-gperf",
"environment": { "distarch": "s390x", "target_arch": "s390x" }
```

`mongod` links `libssl.so.1.1` / `libcrypto.so.1.1`: these binaries are for el8 only. `mongos`, `mongo`, `mongobridge` and `perconadecrypt` also report 8.3.17-5.

## Smoke test

[`smoke-test.sh`](smoke-test.sh): **all passed** ([output](test-results/8.3.17-5-el8/smoke-test.txt)): encryption at rest, collection file encrypted on disk, hot backup + restore, audit log, `perconadecrypt` runs.

## Encryption at rest and audit log: side-by-side check

Two `mongod` instances on the VM (2026-12-11, separate ports, 0.25 GB cache): one with `--enableEncryption --encryptionKeyFile <abs path> --encryptionCipherMode AES256-CBC` and JSON audit log, one plain control. Same document `{name:"SECRET-CARD-4111111111111111"}` inserted into both, `fsync`, clean shutdown, then `grep -rl` over each dbpath.

| Check | Encrypted instance | Plain control |
|---|---|---|
| `serverStatus().encryptionAtRest` | `{ encryptionEnabled: true, encryptionCipherMode: "AES256-CBC", encryptionKeyId: "local" }` | n/a |
| Files containing `SECRET-CARD` in plaintext | **0** | 2 (`WiredTigerLog.0000000001`, `collection-*.wt`) |
| Restart with a wrong master key | refused: exit 1, `WT_TRY_SALVAGE: database corruption detected`, fatal assertion 29056 (`encryption_keydb.cpp`) | n/a |

Audit log (`--auditFormat JSON`): 40 events, including 1 `createUser`, 6 `createCollection`, 4 `createDatabase`, 16 `createIndex`, 1 `dropCollection`, 1 `dropIndex`, 1 `logout`, 1 `shutdown`, 1 `startupOptions`. Samples:

```
{ "atype" : "createUser", "local" : {"ip":"127.0.0.1","port":28101}, "param" : { "user" : "auditdemo", "db" : "tdecheck", "password" : true, ... } }
{ "atype" : "dropCollection", "param" : { "ns" : "tdecheck.cards" }, "result" : 0 }
```

Note: give `--encryptionKeyFile` an absolute path when using `--fork`; a relative path fails with `cannot read stats of the encryption key file`.

## Resmoke suites

| Suite | Source | Result |
|---|---|---|
| `percona_no_passthrough_with_mongod` | Percona | ✅ 5/5 |
| `tde_cbc` | Percona | ✅ 4/4 |
| `tde_gcm` | Percona | ✅ 4/4 |
| `audit` | Percona | ✅ 32/32 |
| `redaction` | Percona | ✅ 9/9 |
| `backup` | Percona | ✅ 12/12 |
| `backup_tde_cbc` | Percona | ✅ 14/14 |
| `backup_tde_gcm` | Percona | ✅ 14/14 |
| `core_tde_cbc` | MongoDB core + Percona TDE | ✅ 4,400/4,400 in a fresh run (an earlier run had 4,399/4,400, see below) |
| `core` | MongoDB | ✅ 4,406/4,406 in a fresh run (an earlier run had 4,405/4,406, see below) |

Counts are resmoke's own totals (test files plus fixture/hook entries). Raw lines: [summary.txt](test-results/8.3.17-5-el8/summary.txt); per-suite reports: `test-results/8.3.17-5-el8/<suite>.json`.

`jstests/core/testing/certs_are_generated.js` checks the test harness's TLS certificates (`<installDir>/x509/`), not the server. In the first full runs `<installDir>/x509/` was empty when it ran (the test's own listing shows `[ ]`), so the test failed in both `core` suites. Re-running only that test with the certificates in place passed in both (`core.certs_rerun.json`, `core_tde_cbc.certs_rerun.json`).

**Confirmed from scratch:** both `core` suites re-run with `run-tests.sh` unchanged into empty output directories. `run-tests.sh` generated the 286 certificate files itself and **all tests passed**: `core_tde_cbc` 4,400/4,400 ([`core_tde_cbc.fresh.json`](test-results/8.3.17-5-el8/core_tde_cbc.fresh.json)) and `core` 4,406/4,406 ([`core.fresh.json`](test-results/8.3.17-5-el8/core.fresh.json)).

This needed a newer `cryptography` than the first venv had (see RHEL 8 notes).

## Packages

Built with `build-rpm.sh` (server, mongos, shell) and `build-mongosh-el8.sh` (mongosh, Node 24.22.1 compiled from source with its bundled OpenSSL). All are attached to the [`v8.3.17-5-el8` release](https://github.com/maheswarareddyuma/psmdb-s390x/releases/tag/v8.3.17-5-el8) with a `SHA256SUMS` file.

| File | Size |
|---|---|
| `psmdb-s390x-8.3.17-5.unofficial.el8.s390x.rpm` (meta) | 6.7 KB |
| `psmdb-s390x-server-8.3.17-5.unofficial.el8.s390x.rpm` | 103 MB |
| `psmdb-s390x-mongos-8.3.17-5.unofficial.el8.s390x.rpm` | 48 MB |
| `psmdb-s390x-shell-8.3.17-5.unofficial.el8.s390x.rpm` (legacy `mongo` shell) | 33 MB |
| `percona-mongodb-mongosh-2.14.1.el8.s390x.rpm` | 46 MB |
| `percona-mongodb-mongosh-2.14.1-s390x.tar.gz` | 65 MB |

The mongosh binary is a big-endian s390x executable and reports `2.14.1`. Clean install and mongosh tests: see [Production validation](#production-validation-2026-12-12).

## Production validation (2026-12-12)

All on the same RHEL 8.10 s390x VM (2 vCPU, 3.4 GB RAM), using the **installed RPMs** (`/usr/bin/mongod`, `mongos`, `mongosh`), not the build tree.

| # | Check | Result |
|---|---|---|
| 1 | RPMs into an empty RHEL 8.10 root (`dnf --installroot`, base repos only, 121 packages); `mongod -f /etc/mongod.conf` as user `mongod` | ✅ dependencies all resolve from RHEL 8 BaseOS/AppStream; server starts. Also installed on the host: `mongod.service` enables, starts, restarts |
| 2 | mongosh 2.14.1 (el8 RPM) against the el8 server | ✅ `buildInfo` 8.3.17-5 / OpenSSL 1.1.1k / s390x; SCRAM-SHA-256 auth, wrong password and unauthenticated reads refused; insert/aggregate/index/update/delete, Long, Decimal128, BinData |
| 3 | Replica set, failover, restart, backup/restore, sharded cluster ([`cluster-test.sh`](cluster-test.sh), [output](test-results/8.3.17-5-el8/cluster-test.txt)) | ✅ all passed |
| 4 | Load and soak, data bigger than RAM ([`soak-test.py`](soak-test.py)) | ✅ 4 h, 5.9 million operations, 0 CRC errors, 0 client errors, no restart, flat memory ([output](test-results/8.3.17-5-el8/soak-test.txt)) |
| 5 | Big-endian behaviour (in `cluster-test.sh` + x86 cross-restore) | ✅ all passed |
| 6 | Encryption at rest + audit log as a script ([`tde-audit-check.sh`](tde-audit-check.sh), [output](test-results/8.3.17-5-el8/tde-audit-check.txt)) | ✅ AES256-CBC and AES256-GCM |
| 7 | Security and patching review | see [SECURITY-8.3.17-5-el8.md](SECURITY-8.3.17-5-el8.md) |

**mongodump/mongorestore** are not part of the PSMDB server build. For these tests mongo-tools `100.14.0` was built on the VM with Go 1.26 from RHEL 8 AppStream (`CGO_ENABLED=0 go build -mod=vendor ./mongodump/main`); they are not packaged yet.

### Replica set and sharded cluster (`cluster-test.sh`)

- **3-node replica set**: 20,000 documents with `w:majority`; `dbHash` identical on all 3 nodes; `validate({full:true})` passes on every node.
- **Failover**: `kill -9` of the primary, a new primary is elected, 5,000 more documents are written while the old primary is down, it restarts and catches up, and `dbHash` matches on all nodes. `rs.stepDown()` moves the primary.
- **Restart**: all 3 nodes shut down cleanly and restart: 25,000 documents, same `dbHash`.
- **Backup/restore**: `mongodump --oplog` → `mongorestore --oplogReplay` into a new node gives the same `dbHash`; a hot backup (`createBackup`) taken from a secondary and started standalone gives the same `dbHash`.
- **Sharded cluster** (config replica set + 2 shard replica sets + mongos): a hashed and a ranged collection, 20,000 documents each, split across both shards; `moveChunk` of 10,000 populated documents and range deletion leave nothing lost or duplicated; `mongodump` through mongos restores correctly; the whole cluster restarts with all data.

### Big-endian (s390x) checks

The test documents use every BSON type whose encoding depends on byte order: int32, int64, double (including -0.0, ±Infinity, NaN, max and min subnormal), Decimal128, Date, Timestamp, BinData, UUID, nested arrays, and non-ASCII strings.

- **Data files written and read back**: every document is regenerated and compared field by field after replication, restart, chunk migration, restore and hot backup (`full=20000`). No mismatches.
- **Index encoding (KeyString)**: 10 range predicates over int32, int64, double, Decimal128, Date, UUID and a nested array field give the same count via the index as via a collection scan, on every node, after restore and through mongos.
- **Replication between nodes**: `dbHash` identical on all members, also after failover and catch-up.
- **mongodump/restore across architectures**: the s390x dump restored on an **x86_64** MongoDB 7.0.50 with mongorestore 100.20.1 gives the **same `dbHash`** (`8af581ed82dda10d196921f3bc0fd441`), and the x86 mongosh generator matches all 20,000 documents ([output](test-results/8.3.17-5-el8/x86-cross-restore.txt)). So the s390x build writes portable BSON and can migrate to or from x86.

### Load and soak test (`soak-test.py`)

- **Dataset bigger than RAM**: 3,000,000 documents with ~2 KB of random payload each, 5.88 GiB of data (5.95 GiB on disk) on a VM with 3.4 GB of RAM. The WiredTiger cache (1.2 GB, default) stayed full, so most reads went to disk. Loading ran at ~32,000 docs/s.
- **Workload**: 4 client processes for **4 hours** against the RPM-installed `mongod.service`: 50% point reads uniform over the whole dataset, 30% updates, 7% inserts, 7% deletes, 6% index range scans. Every document read was checked against a CRC32 stored in it.
- **Result: passed.** 5,876,356 operations (2.94 M reads, 1.76 M updates, 411 k inserts, 411 k delete attempts, 352 k range scans) at a steady 380–470 ops/s.
  - **0 CRC errors, 0 client errors.**
  - **No crash or restart**: the same mongod process (pid 511100) for the whole run, and no `Fatal`, `Invariant` or `BACKTRACE` lines in the log.
  - **Document count exact**: 3,000,000 + 411,116 inserted − 385,767 deleted = 3,025,349. `validate()` passes.
  - **No memory growth**: mongod RSS stayed between 1,148 and 1,196 MB across all 47 five-minute samples (first-third average 1,174 MB, last-third 1,170 MB).
  - p99 latency at the end: reads 13 ms, updates 15 ms, inserts 8 ms, range scans (50 docs) 261 ms.

Limits: one node on a small shared VM, 4 hours rather than days. A longer soak and a replica-set soak on production-sized hardware are still worth doing before relying on it for heavy load.

## RHEL 8 notes

- Test venv on el8: `x509/mkcert.py` (test TLS certificates) needs `cryptography` with `_OID_NAMES`, but current `cryptography` releases refuse OpenSSL 1.1.1 (`must be linked with OpenSSL 3.0.0 or later`) and 3.3.2 lacks `_OID_NAMES`. **`cryptography==42.0.8` with `pyOpenSSL==24.1.0`** works: it builds from source on s390x with Rust and Cargo from the RHEL 8 AppStream (`dnf install rust cargo`) and runs against OpenSSL 1.1.1k.
- Default `python3` on RHEL 8 is 3.6: `build-psmdb.sh` now calls `python3.12` (from 8.10 AppStream) for `install_bazel.py`.
- mongosh on el8 ([`build-mongosh-el8.sh`](build-mongosh-el8.sh)): Node's bundled OpenSSL instead of `--shared-openssl` (as Percona does on el8), and `PYTHON=python3.12` because node-gyp 13 fails on Python 3.6 (`SyntaxError: invalid syntax`).
- Known issues from 8.3.13-4 still apply: an interrupted S3 hot backup still crashes mongod; `createBackup` is now deprecated (PSMDB-2291) and logs a warning.
