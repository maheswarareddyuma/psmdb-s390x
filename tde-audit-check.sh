#!/bin/bash
# Encryption-at-rest and audit-log check for a PSMDB build (any arch).
#
# For each cipher mode (AES256-CBC, AES256-GCM) it starts an encrypted mongod
# with a JSON audit log next to a plain control mongod, writes the same marker
# document to both, shuts them down cleanly and then checks:
#   - serverStatus().encryptionAtRest reports the right cipher
#   - the marker is NOT in plaintext anywhere under the encrypted dbpath
#   - the marker IS in plaintext under the control dbpath (proves the grep works)
#   - the encrypted dbpath refuses to start with a wrong master key
#   - the encrypted dbpath restarts with the right key and the data reads back
#   - the audit log has createUser, createCollection, dropCollection,
#     authenticate (incl. a failed login, result 18) and shutdown events
#
# Usage: ./tde-audit-check.sh [bin_dir]     (bin_dir must hold mongod and mongo)
#   e.g. ./tde-audit-check.sh /usr/bin
# Exits non-zero on the first failure. Needs: openssl, grep.
set -euo pipefail
BIN=${1:-$HOME/psmdb/bazel-bin/install/bin}
MONGOD="$BIN/mongod"; SHELL_BIN="$BIN/mongo"
[ -x "$SHELL_BIN" ] || SHELL_BIN=$(command -v mongo || command -v mongosh)
T=$(mktemp -d /var/tmp/tdecheck.XXXXXX); PE=28201; PC=28202
MARK="SECRET-CARD-4111111111111111"
cleanup(){ for d in "$T"/*/; do "$MONGOD" --dbpath "$d" --shutdown >/dev/null 2>&1 || true; done; rm -rf "$T"; }
trap cleanup EXIT
ok(){ echo "PASS $*"; }
fail(){ echo "FAIL $*"; exit 1; }
js(){ "$SHELL_BIN" --quiet --port "$1" "${@:3}" --eval "$2"; }

"$MONGOD" --version | head -1
"$MONGOD" --version | grep -i openssl || true

for MODE in AES256-CBC AES256-GCM; do
  echo "== $MODE"
  E="$T/enc-$MODE"; C="$T/plain-$MODE"; mkdir -p "$E" "$C"
  openssl rand -base64 32 > "$T/key-$MODE"; chmod 600 "$T/key-$MODE"
  openssl rand -base64 32 > "$T/badkey"; chmod 600 "$T/badkey"
  common=(--bind_ip 127.0.0.1 --fork --wiredTigerCacheSizeGB 0.25 --wiredTigerCollectionBlockCompressor none)
  enc=(--enableEncryption --encryptionKeyFile "$T/key-$MODE" --encryptionCipherMode "$MODE"
       --auditDestination file --auditFormat JSON --auditPath "$E.audit.json")

  "$MONGOD" --dbpath "$E" --port $PE --logpath "$E.log" "${common[@]}" "${enc[@]}" >/dev/null
  "$MONGOD" --dbpath "$C" --port $PC --logpath "$C.log" "${common[@]}" >/dev/null

  st=$(js $PE 'printjson(db.serverStatus().encryptionAtRest)')
  echo "$st" | grep -q "\"encryptionEnabled\" : true" && echo "$st" | grep -q "$MODE" \
    && ok "encryptionAtRest reports $MODE" || fail "encryptionAtRest: $st"

  for p in $PE $PC; do
    js $p "db.getSiblingDB('tdecheck').cards.insertOne({name:'$MARK'}); db.getSiblingDB('tdecheck').cards.createIndex({name:1});
           db.getSiblingDB('tdecheck').tmp.insertOne({x:1}); db.getSiblingDB('tdecheck').tmp.drop();
           db.adminCommand({fsync:1})" >/dev/null
  done
  # auth events: create a user, log in once right and once wrong
  js $PE "db.getSiblingDB('tdecheck').createUser({user:'auditdemo',pwd:'Pw-123456',roles:['read']})" >/dev/null
  js $PE "db.getSiblingDB('tdecheck').auth('auditdemo','Pw-123456')" >/dev/null
  js $PE "db.getSiblingDB('tdecheck').auth('auditdemo','wrong')" >/dev/null 2>&1 || true

  "$MONGOD" --dbpath "$E" --shutdown >/dev/null; "$MONGOD" --dbpath "$C" --shutdown >/dev/null

  n=$( (grep -rl "$MARK" "$E" 2>/dev/null || true) | wc -l)
  [ "$n" -eq 0 ] && ok "marker not found in plaintext under encrypted dbpath" || fail "marker found in $n encrypted files"
  n=$( (grep -rl "$MARK" "$C" 2>/dev/null || true) | wc -l)
  [ "$n" -gt 0 ] && ok "marker found in $n plaintext files of the control (grep works)" || fail "control has no plaintext marker"

  if "$MONGOD" --dbpath "$E" --port $PE --logpath "$E.badkey.log" "${common[@]}" \
       --enableEncryption --encryptionKeyFile "$T/badkey" --encryptionCipherMode "$MODE" >/dev/null 2>&1; then
    "$MONGOD" --dbpath "$E" --shutdown >/dev/null 2>&1 || true
    fail "mongod started with a wrong master key"
  fi
  ok "wrong master key refused"

  "$MONGOD" --dbpath "$E" --port $PE --logpath "$E.log" "${common[@]}" "${enc[@]}" >/dev/null
  r=$(js $PE "print(db.getSiblingDB('tdecheck').cards.findOne().name)")
  [ "$r" = "$MARK" ] && ok "restart with the right key reads the data back" || fail "read back: $r"
  "$MONGOD" --dbpath "$E" --shutdown >/dev/null

  A="$T/audit-$MODE.all"; cat "$E".audit.json* > "$A"   # PSMDB renames the audit log on restart
  for ev in createUser createCollection createIndex dropCollection authenticate shutdown; do
    grep -q "\"atype\" *: *\"$ev\"" "$A" || fail "audit log has no $ev event"
  done
  grep '"atype" *: *"authenticate"' "$A" | grep -q '"result" *: *18' \
    || fail "audit log has no failed authenticate (result 18)"
  ok "audit log: createUser/createCollection/createIndex/dropCollection/authenticate incl. a failed login/shutdown ($(wc -l < "$A") events)"
  rm -rf "$E" "$C"
done
echo "ALL PASSED"
