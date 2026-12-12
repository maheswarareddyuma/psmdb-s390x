# Build and test results: Percona Server for MongoDB 8.3.17-5 on RHEL 8.10 s390x

**Complete.** The server, `mongo` shell, mongosh and the el8 RPMs are built, and every resmoke suite passed except one test-harness check in each of the two `core` suites (see [Resmoke suites](#resmoke-suites)). Packages: [release `v8.3.17-5-el8`](https://github.com/maheswarareddyuma/psmdb-s390x/releases/tag/v8.3.17-5-el8).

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
| `core` | MongoDB | ✅ 4,405/4,406 in the full run; the one failure (`certs_are_generated.js`) passes on re-run |

Counts are resmoke's own totals (test files plus fixture/hook entries). Raw lines: [summary.txt](test-results/8.3.17-5-el8/summary.txt); per-suite reports: `test-results/8.3.17-5-el8/<suite>.json`.

`jstests/core/testing/certs_are_generated.js` checks the test harness's TLS certificates (`<installDir>/x509/`), not the server. In the first full runs `<installDir>/x509/` was empty when it ran (the test's own listing shows `[ ]`), so the test failed in both `core` suites. Re-running only that test with the certificates in place passed in both (`core.certs_rerun.json`, `core_tde_cbc.certs_rerun.json`).

**Confirmed from scratch:** `core_tde_cbc` re-run with `run-tests.sh` unchanged into an empty output directory: `run-tests.sh` generated the 286 certificate files itself and **all 4,400 tests passed** ([`core_tde_cbc.fresh.json`](test-results/8.3.17-5-el8/core_tde_cbc.fresh.json)). The `core` suite (4,406 tests) was not re-run in full; its only failure is the same test and it passes on re-run.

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

The mongosh binary is a big-endian s390x executable and reports `2.14.1`. **Not yet done:** installing these RPMs on a clean el8 machine, and testing mongosh against this server (the el9 mongosh was tested for authentication, CRUD, `buildInfo` and explicit client-side encryption).

## RHEL 8 notes

- Test venv on el8: `x509/mkcert.py` (test TLS certificates) needs `cryptography` with `_OID_NAMES`, but current `cryptography` releases refuse OpenSSL 1.1.1 (`must be linked with OpenSSL 3.0.0 or later`) and 3.3.2 lacks `_OID_NAMES`. **`cryptography==42.0.8` with `pyOpenSSL==24.1.0`** works: it builds from source on s390x with Rust and Cargo from the RHEL 8 AppStream (`dnf install rust cargo`) and runs against OpenSSL 1.1.1k.
- Default `python3` on RHEL 8 is 3.6: `build-psmdb.sh` now calls `python3.12` (from 8.10 AppStream) for `install_bazel.py`.
- mongosh on el8 ([`build-mongosh-el8.sh`](build-mongosh-el8.sh)): Node's bundled OpenSSL instead of `--shared-openssl` (as Percona does on el8), and `PYTHON=python3.12` because node-gyp 13 fails on Python 3.6 (`SyntaxError: invalid syntax`).
- Known issues from 8.3.13-4 still apply: an interrupted S3 hot backup still crashes mongod; `createBackup` is now deprecated (PSMDB-2291) and logs a warning.
