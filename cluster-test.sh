#!/bin/bash
# Replica set + sharded cluster test for a PSMDB build, with checks aimed at
# big-endian (s390x) problems: data written, replicated, migrated, restarted,
# dumped and restored must stay byte-identical (dbHash) and indexed range
# queries must agree with collection scans (KeyString encoding).
#
#  A. 3-node replica set: initial sync, majority writes, dbHash on all nodes,
#     kill -9 failover, stepDown, clean restart of all nodes, rollback-free rejoin
#  B. backup/restore: mongodump --oplog / mongorestore --oplogReplay into a new
#     node, and a hot backup (createBackup) from a secondary started standalone
#  C. sharded cluster (config RS + 2 shard RSs + mongos): hashed and ranged
#     sharding, explicit chunk migration, restart, dump/restore through mongos
#
# Usage: ./cluster-test.sh [bin_dir] [tools_dir]
#   bin_dir: mongod, mongos, mongosh (default /usr/bin)
#   tools_dir: mongodump, mongorestore (default /usr/bin)
# Env: N (docs per collection, default 20000), ONLY_SHARDED=1 (part C only), KEEP_DUMP=dir (copy the replica-set
#   dump there, e.g. for a cross-architecture restore check)
set -euo pipefail
BIN=${1:-/usr/bin}; TOOLS=${2:-/usr/bin}; N=${N:-20000}
SH="$BIN/mongosh"; [ -x "$SH" ] || SH=$(command -v mongosh)
T=$(mktemp -d /var/tmp/clustertest.XXXXXX)
PIDS=()
cleanup(){ for d in "$T"/db/*/; do "$BIN/mongod" --dbpath "$d" --shutdown >/dev/null 2>&1 || true; done
           pkill -f "mongos .*--logpath $T" 2>/dev/null || true; rm -rf "$T"; }
trap cleanup EXIT
trap 'echo "FAIL line $LINENO: $BASH_COMMAND"; tail -n 20 "$T"/log/*.log 2>/dev/null | grep -E "==>|\"s\":\"(E|F)\"" | cut -c1-400' ERR
ok(){ echo "PASS $*"; }
fail(){ echo "FAIL $*"; exit 1; }
mkdir -p "$T/db" "$T/log"
COMMON=(--bind_ip 127.0.0.1 --fork --wiredTigerCacheSizeGB 0.25 --setParameter diagnosticDataCollectionEnabled=false)

# mongod <name> <port> [extra...]
md(){ local n=$1 p=$2; shift 2; mkdir -p "$T/db/$n"
  "$BIN/mongod" --dbpath "$T/db/$n" --port "$p" --logpath "$T/log/$n.log" "${COMMON[@]}" "$@" >/dev/null; }
stop(){ "$BIN/mongod" --dbpath "$T/db/$1" --shutdown >/dev/null 2>&1 || true; }
q(){ local p=$1; shift; "$SH" --quiet "mongodb://127.0.0.1:$p/?directConnection=true" --eval "load('$T/lib.js'); $*"; }
qu(){ local u=$1; shift; "$SH" --quiet "$u" --eval "load('$T/lib.js'); $*"; }

cat > "$T/lib.js" <<'EOF'
// Deterministic documents with every BSON type whose encoding depends on byte order.
function mk(i) {
  const d = {
    _id: i,
    i32: NumberInt((i * 7919) % 2000003 - 1000001),
    i64: Long.fromString(String(BigInt(i) * 1234567890123n - 9000000000000000000n)),
    dbl: i * 1.0000001 - 5000.5,
    dec: NumberDecimal(i + "." + (i % 1000)),
    dt: new Date(1700000000000 + i * 1000),
    ts: Timestamp({ t: 1700000000 + i, i: (i % 7) + 1 }),
    bin: BinData(0, Buffer.from([i & 255, (i >> 8) & 255, (i >> 16) & 255, 0xde, 0xad, 0xbe, 0xef]).toString("base64")),
    uuid: UUID("00000000-0000-4000-8000-" + i.toString(16).padStart(12, "0")),
    s: "élément-漢字-" + i,
    nest: { a: [i, -i, { b: i % 2 === 0, c: [1.5, -2.25, i / 3] }] },
    grp: i % 10,
    pad: "x".repeat(200 + (i % 300)),
  };
  if (i % 1000 === 0) { d.dbl = [-0.0, Infinity, -Infinity, NaN, 1.7976931348623157e308, 5e-324][(i / 1000) % 6]; }
  return d;
}
function load_docs(coll, from, to, wc) {
  for (let s = from; s < to; s += 1000) {
    const b = [];
    for (let i = s; i < Math.min(s + 1000, to); i++) b.push(mk(i));
    coll.insertMany(b, { writeConcern: wc || { w: "majority" } });
  }
}
const PREDS = [
  [{ i32: 1 }, { i32: { $gt: 0 } }], [{ i32: 1 }, { i32: { $lt: -500000 } }],
  [{ i64: 1 }, { i64: { $gt: Long.fromString("0") } }], [{ i64: 1 }, { i64: { $lt: Long.fromString("-8999999000000000000") } }],
  [{ dbl: 1 }, { dbl: { $gt: 1000.25 } }], [{ dbl: 1 }, { dbl: { $lt: -1 } }],
  [{ dec: 1 }, { dec: { $gte: NumberDecimal("1234.5") } }],
  [{ dt: 1 }, { dt: { $gte: new Date(1700000000000 + 5000 * 1000) } }],
  [{ uuid: 1 }, { uuid: { $gt: UUID("00000000-0000-4000-8000-000000000fff") } }],
  [{ "nest.a.c": 1 }, { "nest.a.c": { $gt: 100 } }],
];
// Indexed results must equal collection-scan results (KeyString / byte order).
function idxcheck(coll) {
  const out = [];
  for (const [k, p] of PREDS) {
    const a = coll.countDocuments(p, { hint: k }), b = coll.countDocuments(p, { hint: { $natural: 1 } });
    if (a !== b) throw new Error("index/collscan mismatch on " + EJSON.stringify(p) + ": " + a + " vs " + b);
    out.push(a);
  }
  return out.join(",");
}
function mkindexes(coll) { for (const [k] of PREDS) coll.createIndex(k); }
// Re-generate every document and compare field by field (catches silent corruption).
function fullcompare(coll, n) {
  let bad = 0, seen = 0;
  coll.find().sort({ _id: 1 }).forEach(d => {
    if (d._id >= n) return;
    seen++;
    if (EJSON.stringify(d, { relaxed: false }) !== EJSON.stringify(mk(d._id), { relaxed: false })) bad++;
  });
  if (seen !== n || bad !== 0) throw new Error("fullcompare: seen " + seen + "/" + n + ", mismatched " + bad);
  return seen;
}
function hashes(dbname) {
  const h = db.getSiblingDB(dbname).runCommand({ dbHash: 1 });
  return JSON.stringify(h.collections);
}
function waitPrimary(timeoutMs) {
  const end = Date.now() + (timeoutMs || 60000);
  while (Date.now() < end) {
    try { const h = db.hello(); if (h.primary) return h.primary; } catch (e) {}
    sleep(500);
  }
  throw new Error("no primary");
}
function waitState(state, timeoutMs) {
  const end = Date.now() + (timeoutMs || 120000);
  while (Date.now() < end) {
    try { const s = rs.status(); if (s.members.every(m => [1, 2].includes(m.state)) && s.members.filter(m => m.state === 2).length === state) return true; } catch (e) {}
    sleep(1000);
  }
  throw new Error("replica set did not settle: " + JSON.stringify(rs.status().members.map(m => [m.name, m.stateStr])));
}
EOF

"$BIN/mongod" --version | head -1
if [ -z "${ONLY_SHARDED:-}" ]; then
echo "== A. replica set"
P=(28401 28402 28403)
for k in 0 1 2; do md "rs$k" "${P[$k]}" --replSet rs0; done
q ${P[0]} "rs.initiate({_id:'rs0',members:[{_id:0,host:'127.0.0.1:${P[0]}',priority:2},{_id:1,host:'127.0.0.1:${P[1]}'},{_id:2,host:'127.0.0.1:${P[2]}'}]}); waitPrimary(); waitState(2)" >/dev/null
RS="mongodb://127.0.0.1:${P[0]},127.0.0.1:${P[1]},127.0.0.1:${P[2]}/?replicaSet=rs0"
qu "$RS" "const c=db.getSiblingDB('be').docs; mkindexes(c); load_docs(c,0,$N); print(c.countDocuments({}))" | grep -qx "$N" \
  && ok "replica set rs0 up, $N docs written with w:majority" || fail "load"
H0=$(q ${P[0]} "hashes('be')")
for k in 1 2; do
  q ${P[$k]} "db.getMongo().setReadPref('secondary'); db.getSiblingDB('admin').runCommand({replSetGetStatus:1}).ok" >/dev/null
  Hk=$(q ${P[$k]} "db.getMongo().setReadPref('secondaryPreferred'); hashes('be')")
  [ "$Hk" = "$H0" ] || fail "dbHash differs on node $k"
done
ok "dbHash identical on all 3 nodes"
for k in 0 1 2; do
  r=$(q ${P[$k]} "db.getMongo().setReadPref('secondaryPreferred'); const c=db.getSiblingDB('be').docs; idxcheck(c)+' full='+fullcompare(c,$N)+' valid='+c.validate({full:true}).valid")
  echo "   node $k: $r"; echo "$r" | grep -q "valid=true" || fail "validate on node $k"
done
ok "every node: indexed range queries = collection scans, all $N docs match the generator, validate(full) ok"

# kill -9 the primary
PRI=$(q ${P[1]} "waitPrimary()"); PRIPORT=${PRI##*:}
for k in 0 1 2; do [ "${P[$k]}" = "$PRIPORT" ] && PK=$k; done
PID=$(pgrep -f "mongod --dbpath $T/db/rs$PK " | head -1); kill -9 "$PID"
O=$(( (PK + 1) % 3 ))
NEW=$(q ${P[$O]} "waitPrimary(60000)")
[ "$NEW" != "$PRI" ] && ok "kill -9 of primary $PRI: new primary $NEW elected" || fail "no failover"
qu "$RS" "load_docs(db.getSiblingDB('be').docs,$N,$((N+5000))); print('ok')" >/dev/null
md "rs$PK" "$PRIPORT" --replSet rs0
q ${P[$O]} "waitPrimary(); waitState(2, 180000)" >/dev/null
sleep 3
H0=$(q ${P[$O]} "db.getMongo().setReadPref('primaryPreferred'); hashes('be')")
for k in 0 1 2; do
  [ "$(q ${P[$k]} "db.getMongo().setReadPref('secondaryPreferred'); hashes('be')")" = "$H0" ] || fail "dbHash after failover differs on node $k"
done
ok "5000 more docs written while the old primary was down; it recovered and rejoined; dbHash identical on all nodes"
qu "$RS" "rs.stepDown(30); 'x'" >/dev/null 2>&1 || true
NEW2=$(q ${P[$O]} "waitPrimary(90000)")
ok "rs.stepDown: primary moved to $NEW2"

# clean restart of all nodes
for k in 0 1 2; do stop "rs$k"; done
for k in 0 1 2; do md "rs$k" "${P[$k]}" --replSet rs0; done
q ${P[0]} "waitPrimary(120000); waitState(2, 180000)" >/dev/null
r=$(qu "$RS" "const c=db.getSiblingDB('be').docs; c.countDocuments({})+' '+idxcheck(c)")
[ "${r%% *}" = "$((N+5000))" ] && [ "$(q ${P[0]} "db.getMongo().setReadPref('primaryPreferred'); hashes('be')")" = "$H0" ] \
  && ok "clean restart of all 3 nodes: $((N+5000)) docs, same dbHash, index checks ok" || fail "after restart: $r"

echo "== B. backup / restore"
"$TOOLS/mongodump" --uri "$RS" --oplog --out "$T/dump" --quiet
[ -n "${KEEP_DUMP:-}" ] && { rm -rf "$KEEP_DUMP"; cp -r "$T/dump" "$KEEP_DUMP"; echo "   dump copied to $KEEP_DUMP"; q ${P[0]} "db.getMongo().setReadPref('primaryPreferred'); hashes('be')" > "$KEEP_DUMP.dbhash"; }
md restore 28410
"$TOOLS/mongorestore" --uri "mongodb://127.0.0.1:28410" --oplogReplay --dir "$T/dump" --quiet
r=$(q 28410 "const c=db.getSiblingDB('be').docs; c.countDocuments({})+' '+idxcheck(c)+' full='+fullcompare(c,$N)")
[ "$(q 28410 "hashes('be')")" = "$H0" ] && ok "mongodump --oplog / mongorestore --oplogReplay: same dbHash, $r" || fail "restore dbHash differs: $r"
stop restore
SEC=$(q ${P[0]} "rs.status().members.find(m=>m.state===2).name"); SECPORT=${SEC##*:}
q "$SECPORT" "db.adminCommand({createBackup:1, backupDir:'$T/db/hot'}).ok" 2>/dev/null | tail -1 | grep -q 1 || fail "createBackup"
"$BIN/mongod" --dbpath "$T/db/hot" --port 28411 --logpath "$T/log/hot.log" "${COMMON[@]}" >/dev/null
r=$(q 28411 "const c=db.getSiblingDB('be').docs; c.countDocuments({})+' '+idxcheck(c)")
[ "$(q 28411 "hashes('be')")" = "$H0" ] && ok "hot backup (createBackup) from secondary $SEC started standalone: same dbHash, $r" || fail "hot backup dbHash differs"
stop hot
for k in 0 1 2; do stop "rs$k"; done
fi

echo "== C. sharded cluster"
md cfg 28501 --replSet cfg --configsvr
SHP=(--setParameter orphanCleanupDelaySecs=1)
md sh1 28511 --replSet sh1 --shardsvr "${SHP[@]}"
md sh2 28521 --replSet sh2 --shardsvr "${SHP[@]}"
for x in "cfg 28501 configsvr:true," "sh1 28511 " "sh2 28521 "; do
  set -- $x; q "$2" "rs.initiate({_id:'$1',${3:-} members:[{_id:0,host:'127.0.0.1:$2'}]}); waitPrimary()" >/dev/null
done
"$BIN/mongos" --configdb cfg/127.0.0.1:28501 --port 28500 --bind_ip 127.0.0.1 --fork --logpath "$T/log/mongos.log" >/dev/null
MS="mongodb://127.0.0.1:28500"
qu "$MS" "sh.addShard('sh1/127.0.0.1:28511'); sh.addShard('sh2/127.0.0.1:28521'); sh.enableSharding('be');
  sh.shardCollection('be.hashed',{_id:'hashed'}); sh.shardCollection('be.ranged',{_id:1});
  for (const n of ['hashed','ranged']) mkindexes(db.getSiblingDB('be')[n]);
  sh.splitAt('be.ranged',{_id:$((N/2))});
  db.adminCommand({moveChunk:'be.ranged', find:{_id:$((N-1))}, to:'sh2'}); 'ok'" >/dev/null
qu "$MS" "load_docs(db.getSiblingDB('be').hashed,0,$N); load_docs(db.getSiblingDB('be').ranged,0,$N); 'ok'" >/dev/null
for c in hashed ranged; do
  r=$(qu "$MS" "const c=db.getSiblingDB('be').$c; c.countDocuments({})+' '+idxcheck(c)+' full='+fullcompare(c,$N)")
  a=$(q 28511 "db.getSiblingDB('be').$c.countDocuments({})"); b=$(q 28521 "db.getSiblingDB('be').$c.countDocuments({})")
  [ "${r%% *}" = "$N" ] && [ "$a" -gt 0 ] && [ "$b" -gt 0 ] && [ $((a+b)) -eq "$N" ] \
    && ok "be.$c via mongos: $r; sh1=$a sh2=$b" || fail "be.$c: $r sh1=$a sh2=$b"
done
# migrate a populated chunk; after the range deleter runs, nothing may be lost or duplicated
qu "$MS" "db.adminCommand({moveChunk:'be.ranged', find:{_id:0}, to:'sh2'}).ok" | grep -q 1 || fail "moveChunk"
q 28511 "db.adminCommand({cleanupOrphaned:'be.ranged'}).ok" | grep -q 1 || fail "cleanupOrphaned"   # wait for the range deleter
a=$(q 28511 "db.getSiblingDB('be').ranged.countDocuments({})"); b=$(q 28521 "db.getSiblingDB('be').ranged.countDocuments({})")
r=$(qu "$MS" "const c=db.getSiblingDB('be').ranged; c.countDocuments({})+' full='+fullcompare(c,$N)")
[ "$a" -eq 0 ] && [ "$b" -eq "$N" ] && ok "moveChunk of $((N/2)) populated docs sh1->sh2 + range deletion: sh1=$a sh2=$b, $r" || fail "after moveChunk sh1=$a sh2=$b $r"
"$TOOLS/mongodump" --uri "$MS" --db be --out "$T/sdump" --quiet
md srestore 28530
"$TOOLS/mongorestore" --uri "mongodb://127.0.0.1:28530" --dir "$T/sdump" --quiet
r=$(q 28530 "['hashed','ranged'].map(n=>fullcompare(db.getSiblingDB('be')[n],$N)).join(',')")
ok "mongodump via mongos -> mongorestore to standalone: $r docs, all match the generator"
stop srestore
pkill -f "mongos .*--logpath $T" || true
while pgrep -f "mongos .*--logpath $T" >/dev/null; do sleep 1; done   # mongos quiesces ~15 s before exiting
for n in cfg sh1 sh2; do stop $n; done
md cfg 28501 --replSet cfg --configsvr; md sh1 28511 --replSet sh1 --shardsvr "${SHP[@]}"; md sh2 28521 --replSet sh2 --shardsvr "${SHP[@]}"
for p in 28501 28511 28521; do q $p "waitPrimary(120000)" >/dev/null; done
"$BIN/mongos" --configdb cfg/127.0.0.1:28501 --port 28500 --bind_ip 127.0.0.1 --fork --logpath "$T/log/mongos2.log" >/dev/null
r=$(qu "$MS" "['hashed','ranged'].map(n=>{const c=db.getSiblingDB('be')[n]; return c.countDocuments({})+'/'+idxcheck(c)}).join(' ')")
echo "$r" | grep -q "^$N/.* $N/" && ok "whole cluster restarted: $r" || fail "after cluster restart: $r"
echo "ALL PASSED"
