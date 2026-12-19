#!/usr/bin/env bash
# 本番DBへ開発用の接続が届かないかを確かめる（#240）。公開前（migrate-from-vps.sh）に必ず通す。
#
#   deploy/subpc/db-safety-check.sh
#
# サブPCの MySQL には各アプリの開発用DBが同居している。DB名が違っても、全体権限（*.*）を持つ
# ユーザーや、パスワードで入れる root で接続している開発環境があると、開発セッションの誤操作
# （migrate reset・DROP など）が本番DBに届く。次のどれかが残っていれば終了コード1で止める。
#
#   1. root がパスワードで接続できる（auth_socket 以外の認証）
#   2. root・MySQL の内部アカウント以外に、全体権限（*.*）を持つユーザーがいる
#   3. 本番の2ユーザー以外に、本番DBに当たるDB単位の権限（ワイルドカードを含む）を持つユーザーがいる
#
# 前提: `sudo mysql` で root に入れること。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deploy/subpc/lib.sh
. "$SCRIPT_DIR/lib.sh"

load_env
read -r APP_USER MIG_USER DB_NAME < <(python3 -I -c '
import sys, urllib.parse
a = urllib.parse.urlparse(sys.argv[1]); m = urllib.parse.urlparse(sys.argv[2])
print(urllib.parse.unquote(a.username or "-"), urllib.parse.unquote(m.username or "-"), (a.path or "").lstrip("/") or "-")
' "${DATABASE_URL:?}" "${MIGRATE_DATABASE_URL:?}")
for value in "$APP_USER" "$MIG_USER" "$DB_NAME"; do
  [[ "$value" =~ ^[A-Za-z0-9_]+$ ]] || { echo "Error: 使えない文字を含みます: $value" >&2; exit 1; }
done

# MySQL が自分で使う内部アカウント。debian-sys-maint の資格情報は root しか読めない
# /etc/mysql/debian.cnf にあり、開発環境からは使えないので対象外にする。
SYSTEM_USERS="'root','mysql.sys','mysql.session','mysql.infoschema','debian-sys-maint'"

query() { sudo mysql --batch --skip-column-names -e "$1"; }

problems=0

root_with_password="$(query "SELECT CONCAT(user,'@',host,' (',plugin,')') FROM mysql.user WHERE user='root' AND plugin <> 'auth_socket';")"
if [[ -n "$root_with_password" ]]; then
  problems=1
  echo "NG: root がパスワードで接続できます（開発環境の DATABASE_URL に root を書くと本番DBまで届く）:"
  sed 's/^/  /' <<<"$root_with_password"
  echo "  → root を使っているアプリを専用ユーザーへ切り替えたうえで、"
  echo "    ALTER USER 'root'@'<host>' IDENTIFIED WITH auth_socket; で戻す"
fi

global_users="$(query "SELECT DISTINCT GRANTEE FROM information_schema.USER_PRIVILEGES
  WHERE PRIVILEGE_TYPE <> 'USAGE'
    AND SUBSTRING_INDEX(SUBSTRING_INDEX(GRANTEE, '''', 2), '''', -1) NOT IN (${SYSTEM_USERS});")"
if [[ -n "$global_users" ]]; then
  problems=1
  echo "NG: 全体権限（*.*）を持つユーザーがいます:"
  sed 's/^/  /' <<<"$global_users"
  echo "  → REVOKE ALL PRIVILEGES, GRANT OPTION FROM <user>; のうえ、そのアプリのDBだけへ付け直す"
  echo "    （clip-hive の開発用ユーザーは scripts/setup-db.sh を流し直せば直る）"
fi

db_users="$(query "SELECT DISTINCT CONCAT('''',User,'''@''',Host,''' on ',Db) FROM mysql.db
  WHERE '${DB_NAME}' LIKE Db AND User NOT IN ('${APP_USER}','${MIG_USER}');")"
if [[ -n "$db_users" ]]; then
  problems=1
  echo "NG: 本番の2ユーザー以外に、本番DB（${DB_NAME}）へ権限を持つユーザーがいます:"
  sed 's/^/  /' <<<"$db_users"
fi

if ((problems)); then
  echo "本番DBを開発用の接続から切り離せていないため、ここで止めます。"
  exit 1
fi
echo "OK: 本番DB（${DB_NAME}）に届くのは ${APP_USER} と ${MIG_USER} だけです"
