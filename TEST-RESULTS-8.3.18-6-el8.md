# Build and test results: Percona Server for MongoDB 8.3.18-6 on RHEL 8.10 s390x

Security release ([release notes](https://docs.percona.com/percona-server-for-mongodb/8.3/release_notes/8.3.18-6.html)). Built, smoke-tested, all 10 resmoke suites passed, RPM upgrade from 8.3.17-5 checked. Packages: [release `v8.3.18-6-el8`](https://github.com/maheswarareddyuma/psmdb-s390x/releases/tag/v8.3.18-6-el8).

## Environment

| | |
|---|---|
| Source | `psmdb-8.3.18-6` (git `fd84ad0a`) + [s390x patch](patches/psmdb-8.3.18-6-s390x.patch) (the 8.3.17-5 patch, applied unchanged) |
| Build | `build-psmdb.sh`, `--config=psmdb_opt_release`, GCC, allocator `tcmalloc-gperf` |
| Machine | 2 vCPU, 3.4 GB RAM + 8 GB swap, 50 GB disk, RHEL 8.10, OpenSSL 1.1.1k |
| Build time | 100,150 s (27 h 49 min) for server and test shell, mostly waiting on swap; 10,282 actions, 0 errors |

**Compiler:** from 8.3.18-6 Percona's Bazel config defaults to Clang. These builds pass `--//bazel/config:compiler_type=gcc`, as used for 8.3.17-5.

## Smoke test

All passed ([output](test-results/8.3.18-6-el8/smoke-test.txt)): encryption at rest, encrypted collection files, hot backup and restore, audit log, `perconadecrypt` runs.

## Resmoke suites

| Suite | Result |
|---|---|
| `percona_no_passthrough_with_mongod` | ✅ 5/5 |
| `tde_cbc` | ✅ 4/4 |
| `tde_gcm` | ✅ 4/4 |
| `audit` | ✅ 32/32 |
| `redaction` | ✅ 9/9 |
| `backup` | ✅ 12/12 |
| `backup_tde_cbc` | ✅ 14/14 |
| `backup_tde_gcm` | ✅ 14/14 |
| `core_tde_cbc` | ✅ 4,418/4,418 |
| `core` | ✅ 4,424/4,424 |

JSON reports: [test-results/8.3.18-6-el8/](test-results/8.3.18-6-el8/).

## RPM upgrade from 8.3.17-5

In a `ubi8` s390x container: installed the 8.3.17-5 server, mongos and metapackage, inserted 1,000 documents, edited `/etc/mongod.conf`, upgraded to 8.3.18-6. The server started, reported 8.3.18-6, kept all 1,000 documents and the config edit, FCV 8.3.

## Not repeated for this version

Replica set / sharding / failover, soak, big-endian and x86 cross-restore, and TDE/audit side-by-side checks were last run on [8.3.17-5](TEST-RESULTS-8.3.17-5-el8.md). The shell RPM's upgrade was not tested. `mongosh` 2.14.3 was built afterwards, see below.

## mongosh 2.14.3

Built with `build-mongosh-el8.sh` and tested in a `ubi8` s390x container against the 8.3.18-6 server: install, `--version`, password authentication, insert of 1,000 documents, aggregation, and explicit client-side field-level encryption with a local key. All passed. Automatic encryption isn't available (it needs Atlas or MongoDB Enterprise). Not tested: upgrade from 2.14.1, Kerberos login, the tarball.
