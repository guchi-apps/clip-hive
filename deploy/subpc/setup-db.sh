#!/usr/bin/env bash
# サブPC本番のDBと専用ユーザーを作る（#240）。何度流しても同じ状態になる。
#
#   deploy/subpc/setup-db.sh
#
# shared/.env の DATABASE_URL（アプリ用）と MIGRATE_DATABASE_URL（マイグレーション用）から
# DB名・ユーザー・パスワードを読み、どちらも**本番DBだけ**に権限を付ける。開発用DBと同じ MySQL に
# 同居するため、本番のユーザーが他のDBに触れず、他のユーザーも本番DBに触れない形にする
# （後者は db-safety-check.sh が確かめる）。
#
# 前提: `sudo mysql` で root に入れること（root は auth_socket）。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deploy/subpc/lib.sh
. "$SCRIPT_DIR/lib.sh"

load_env
: "${DATABASE_URL:?shared/.env に DATABASE_URL がありません}"
: "${MIGRATE_DATABASE_URL:?shared/.env に MIGRATE_DATABASE_URL がありません}"

# URL を「ユーザー パスワード DB名」に分ける。値はシェルへ展開せず argv で渡す。
parse_url() {
  python3 -I -c '
import sys, urllib.parse
u = urllib.parse.urlparse(sys.argv[1])
print(urllib.parse.unquote(u.username or ""))
print(urllib.parse.unquote(u.password or ""))
print((u.path or "").lstrip("/"))
' "$1"
}

{ read -r APP_USER; read -r APP_PASSWORD; read -r DB_NAME; } < <(parse_url "$DATABASE_URL")
{ read -r MIG_USER; read -r MIG_PASSWORD; read -r MIG_DB_NAME; } < <(parse_url "$MIGRATE_DATABASE_URL")

for name in APP_USER APP_PASSWORD DB_NAME MIG_USER MIG_PASSWORD; do
  [[ -n "${!name}" ]] || { echo "Error: URL から $name を取れませんでした" >&2; exit 1; }
done
[[ "$DB_NAME" == "$MIG_DB_NAME" ]] || { echo "Error: DATABASE_URL と MIGRATE_DATABASE_URL のDB名が違います" >&2; exit 1; }
[[ "$APP_USER" != "$MIG_USER" ]] || { echo "Error: アプリ用とマイグレーション用は別のユーザーにしてください" >&2; exit 1; }
for value in "$DB_NAME" "$APP_USER" "$MIG_USER"; do
  [[ "$value" =~ ^[A-Za-z0-9_]+$ ]] || { echo "Error: 使えない文字を含みます（英数字と _ のみ）: $value" >&2; exit 1; }
done

sql_string() { printf "%s" "$1" | sed "s/'/''/g"; }
APP_PW="$(sql_string "$APP_PASSWORD")"
MIG_PW="$(sql_string "$MIG_PASSWORD")"

echo "本番DB: $DB_NAME / アプリ用: $APP_USER / マイグレーション用: $MIG_USER"

user_sql() {
  local user="$1" password="$2" grants="$3" host
  for host in localhost 127.0.0.1; do
    cat <<EOSQL
CREATE USER IF NOT EXISTS '${user}'@'${host}' IDENTIFIED BY '${password}';
ALTER USER '${user}'@'${host}' IDENTIFIED BY '${password}';
REVOKE ALL PRIVILEGES, GRANT OPTION FROM '${user}'@'${host}';
GRANT ${grants} ON \`${DB_NAME}\`.* TO '${user}'@'${host}';
EOSQL
  done
}

{
  printf 'CREATE DATABASE IF NOT EXISTS `%s` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;\n' "$DB_NAME"
  user_sql "$APP_USER" "$APP_PW" "SELECT, INSERT, UPDATE, DELETE"
  # 移行時のデータ取り込み（migrate-from-vps.sh）もこのユーザーで行うため、DML も持たせる。
  user_sql "$MIG_USER" "$MIG_PW" "CREATE, ALTER, DROP, INDEX, REFERENCES, SELECT, INSERT, UPDATE, DELETE"
  echo "FLUSH PRIVILEGES;"
} | sudo mysql

echo "OK: 本番DBと専用ユーザーを用意しました"
