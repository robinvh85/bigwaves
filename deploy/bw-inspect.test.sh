#!/usr/bin/env bash
# Checks that bw-inspect stays read-only and keeps secrets in: deploy/bw-inspect.test.sh
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

db="$tmp/bw.db"
sqlite3 "$db" >/dev/null <<'SQL'
PRAGMA journal_mode = WAL;
CREATE TABLE pairs (id INTEGER PRIMARY KEY, name TEXT NOT NULL);
CREATE TABLE ema1d_pairs (id INTEGER PRIMARY KEY, pair_id INTEGER NOT NULL);
CREATE TABLE ema1d_todos (id INTEGER PRIMARY KEY, ema1d_pair_id INTEGER, action TEXT, side TEXT, signal_date TEXT,
  status TEXT, attempts INTEGER, position_id INTEGER, run_after TEXT, updated_at TEXT, last_error TEXT);
INSERT INTO pairs VALUES (1, 'CFXUSDT');
INSERT INTO ema1d_pairs VALUES (5, 1);
INSERT INTO ema1d_todos VALUES (10, 5, 'OPEN', 'SHORT', '2026-12-22', 'FAILED', 1, NULL, NULL, 'now', 'conflict: x'),
                               (11, 5, 'OPEN', 'SHORT', '2026-12-21', 'DONE', 1, 3, NULL, 'now', '');
SQL
cat > "$tmp/env" <<EOF
DB_PATH=$db
BINANCE_BASE_URL=http://127.0.0.1:9
BINANCE_API_KEY=key-must-not-leak
BINANCE_SECRET_KEY=secret-must-not-leak
EOF
echo "TOPSECRET" > "$tmp/secret.txt"

export BW_INSPECT_ENV="$tmp/env"
bw() { bash "$here/bw-inspect" "$@" 2>&1; }
fails=0
ok() { echo "ok   $1"; }
ko() { echo "FAIL $1: $2"; fails=$((fails + 1)); }
# expect NAME STATUS(0|nonzero) PATTERN -- ARGS...: exit status and output must match.
expect() {
  local name="$1" want="$2" pat="$3" out st=0
  shift 4
  out="$(bw "$@")" || st=$?
  if [[ "$want" == 0 && $st -ne 0 ]] || [[ "$want" != 0 && $st -eq 0 ]]; then ko "$name" "exit $st: $out"; return; fi
  if ! grep -Eq -- "$pat" <<<"$out"; then ko "$name" "output: $out"; return; fi
  if grep -q "must-not-leak\|TOPSECRET" <<<"$out"; then ko "$name" "leaked a secret: $out"; return; fi
  ok "$name"
}

expect "todos lists only open ones" 0 'CFXUSDT.*FAILED.*conflict: x' -- todos
[[ "$(bw todos)" != *DONE* ]] && ok "todos skips DONE" || ko "todos skips DONE" "$(bw todos)"
expect "todos N must be a number" 1 'N must be a number' -- todos '1; DROP TABLE pairs'
expect "sql select" 0 'CFXUSDT' -- sql "SELECT name FROM pairs"
expect "sql with, multi-line" 0 'CFXUSDT' -- sql $'  WITH x AS (SELECT name FROM pairs)\nSELECT * FROM x'
expect "sql refuses DELETE" 1 'only SELECT' -- sql "DELETE FROM pairs"
expect "sql refuses dot-commands" 1 'only SELECT' -- sql ".shell echo pwned"
expect "sql refuses PRAGMA" 1 'only SELECT' -- sql "PRAGMA journal_mode=DELETE"
expect "sql read-only after SELECT" 1 'readonly|read-only' -- sql "SELECT 1; DELETE FROM pairs"
expect "sql read-only in WITH" 1 'readonly|read-only' -- sql "WITH x AS (SELECT 1) DELETE FROM pairs"
expect "sql no ATTACH" 1 'safe mode' -- sql "SELECT 1; ATTACH '$tmp/x.db' AS x"
expect "sql no readfile" 1 'safe mode|no such function' -- sql "SELECT readfile('$tmp/secret.txt')"
expect "sql no writefile" 1 'safe mode|no such function' -- sql "SELECT writefile('$tmp/w.txt', 'x')"
expect "sql no load_extension" 1 'safe mode|no such function' -- sql "SELECT load_extension('x')"
expect "sql no sessions" 1 'off limits' -- sql "SELECT id FROM Sessions"
expect "sql one argument only" 1 'usage' -- sql "SELECT 1" ".shell id"
[[ ! -e "$tmp/w.txt" ]] && ok "nothing written" || ko "nothing written" "w.txt exists"
[[ "$(sqlite3 "$db" 'SELECT count(*) FROM pairs')" == 1 ]] && ok "DB unchanged" || ko "DB unchanged" "pairs changed"
expect "binance bad asset" 1 'bad asset' -- binance 'CFX&type=X'
expect "binance error keeps the key in" 1 'curl|binance' -- binance CFX
expect "unknown command shows usage" 1 'bw-inspect todos' -- rm -rf /
BW_INSPECT_ENV="$tmp/missing" expect "needs the env file" 1 'cannot read' -- todos

echo
((fails == 0)) && echo "all passed" || { echo "$fails failed"; exit 1; }
