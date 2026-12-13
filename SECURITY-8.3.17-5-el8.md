# Security and patching assessment: PSMDB 8.3.17-5 el8 s390x (unofficial)

## OpenSSL 1.1.1k on RHEL 8
- The server links the system `libssl.so.1.1`/`libcrypto.so.1.1` (openssl-libs 1.1.1k-19.el8_10 on the VM), it does not bundle OpenSSL. So OpenSSL fixes arrive with `dnf update openssl-libs`, no rebuild needed.
- "1.1.1k" is only the upstream base. Upstream 1.1.1 went EOL in Sep 2023, but Red Hat backports CVE fixes into its el8 package for the RHEL 8 life cycle (maintenance to May 2029, ELS after). Judge it by the `-NN.el8_10` release and RHSA errata, not by the version string.
- Risk: you depend on the RHEL 8 subscription/repos staying current. The VM is **not registered** and uses local mirror repos (148.100.42.7); confirm that mirror syncs RHEL 8 errata, or the system OpenSSL will silently fall behind.
- Limits of 1.1.1: no TLS 1.3-only features from 3.x, no OpenSSL 3 FIPS provider. The FIPS module here is the RHEL 8 one (FIPS 140-2 validated for el8 only when the OS is in FIPS mode).
- mongosh on el8 uses **Node's bundled OpenSSL 3.x**, not the system one, so mongosh needs its own rebuild when Node ships an OpenSSL fix.

## Unofficial build: what "patching is on you" means
| Component | Who patches | How |
|---|---|---|
| mongod/mongos/mongo (PSMDB) | you | rebuild from each new psmdb-8.3.x tag (~13 h on this VM) with the s390x patch, rerun tests |
| Bundled 3rd-party libs inside mongod (WiredTiger, zlib, snappy, zstd, ICU, boost, abseil, grpc, etc.) | you | come only with a PSMDB rebuild |
| System libs (OpenSSL, cyrus-sasl, openldap, krb5, curl, glibc) | Red Hat | `dnf update` + restart mongod |
| mongosh + Node 24 | you | rebuild with build-mongosh-el8.sh on new mongosh/Node releases |
| mongodump/mongorestore (mongo-tools, Go) | you | rebuild with the Go toolset |

## Recommendations
1. Watch: Percona PSMDB release notes / MongoDB security alerts (mongodb.com/alerts), Node.js security releases, RHSA for openssl/cyrus-sasl/openldap/krb5/curl.
2. Target patch SLA: critical server CVE → rebuild within days; keep the build VM and build scripts ready (Bazel cache was deleted 2026-12-12, so next rebuild is a full ~13 h).
3. Run `dnf updateinfo list --security` monthly on hosts; restart mongod after OpenSSL updates (`lsof | grep DEL.*libssl` shows stale libs).
4. Hardening: enable auth (`percona-server-mongodb-enable-auth.sh`), keep `bindIp` narrow, use TLS (`net.tls.mode: requireTLS`, TLS 1.2+), KMIP/Vault for TDE keys instead of a key file, audit log on, SELinux enforcing (VM currently has SELinux **disabled**, so the shipped mongod.pp policy was not exercised).
5. Sign RPMs (no GPG signature today; installs need `--nogpgcheck`) and publish SHA256SUMS (done).
6. No vendor support: keep a tested rollback (previous RPMs + backups) and a plan to move to an officially supported platform/version if a fix can't be ported.
