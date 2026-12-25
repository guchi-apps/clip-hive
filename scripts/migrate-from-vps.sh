#!/usr/bin/env bash
# VPS の clip-hive（DB・動画ファイル）をサブPC本番へ移す（#240）。サブPC上で実行する。
#
#   # 1. 下見（VPS を動かしたまま動画だけ先に写す。何度流してもよい）
#   scripts/migrate-from-vps.sh --vps <ssh先> --preseed
#   # 2. VPS のアプリを止めてから本番の移行（最終の差分 rsync＋DB 取り込み＋照合）
#   scripts/migrate-from-vps.sh --vps <ssh先> --vps-url https://<VPS版のURL> [--dry-run]
#
# オプション:
#   --vps <ssh先>         VPS への ssh の宛先（~/.ssh/config の Host 名や user@host）
#   --vps-dir <dir>       VPS 上の配置先（既定 /home/github-user/apps/clip-hive）
#   --vps-run-as <user>   VPS 側のコマンドを sudo -n -u <user> で実行する（配置先を読めないユーザーで入るとき）
#   --vps-url <url>       VPS 版の URL。/api/app-version が応答する（＝まだ動いている）なら中止する
#   --preseed             動画の rsync だけを行う（停止確認・DB・照合はしない）
#   --dry-run             確認だけ行い、rsync も DB 取り込みもしない
#
# 順序の前提（計画レビュー #240）: DB のダンプと storage/ の rsync は別の時点のコピーなので、
# VPS が書き込みを受けている間に取ると、その後の追加・削除がサブPCに残らない。本番の移行は
# 必ず VPS のアプリを止めてから行う。**VPS の DB と storage/ は消さない**（切り戻し先として残す）。
#
# DB はスキーマを移さず、サブPC側で prisma migrate deploy（deploy.sh）が作ったテーブルへ
# データだけを入れる。VPS は MariaDB、サブPCは MySQL で、DDL の方言差を持ち込まないため。
# そのため適用済みマイグレーションの一覧が両側で一致していることを先に確かめる。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=deploy/subpc/lib.sh
. "$ROOT_DIR/deploy/subpc/lib.sh"

VPS=""
VPS_DIR="/home/github-user/apps/clip-hive"
VPS_RUN_AS=""
VPS_URL=""
PRESEED=false
DRY_RUN=false
DISK_MARGIN_BYTES=$((5 * 1024 * 1024 * 1024))

while (($#)); do
  case "$1" in
    --vps) VPS="${2:?}"; shift 2 ;;
    --vps-dir) VPS_DIR="${2:?}"; shift 2 ;;
    --vps-run-as) VPS_RUN_AS="${2:?}"; shift 2 ;;
    --vps-url) VPS_URL="${2:?}"; shift 2 ;;
    --preseed) PRESEED=true; shift ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h | --help) sed -n '2,26p' "$0"; exit 0 ;;
    *) echo "不明なオプション: $1" >&2; exit 2 ;;
  esac
done
[[ -n "$VPS" ]] || { echo "--vps を指定してください" >&2; exit 2; }
if [[ "$PRESEED" == false && -z "$VPS_URL" ]]; then
  echo "本番の移行には --vps-url が必要です（VPS 版が止まっていることを確かめるため）" >&2
  exit 2
fi

load_env
: "${STORAGE_LOCAL_DIR:?shared/.env に STORAGE_LOCAL_DIR（絶対パス）がありません}"
[[ "$STORAGE_LOCAL_DIR" == /* ]] || { echo "STORAGE_LOCAL_DIR は絶対パスで書いてください" >&2; exit 1; }
LOCAL_STORAGE="$STORAGE_LOCAL_DIR"

# VPS 側で走らせる処理。ssh の引数へ組み立てると引用符が崩れるため、標準入力でスクリプトごと送る。
REMOTE_SCRIPT='
set -euo pipefail
cd "$1"; mode="$2"; shift 2
# .env の値は引用符で囲まれていることがあるので、前後の1組だけ外す（#245）。
# この部分は単一引用符で囲んだ文字列の中なので、単一引用符は printf で作る。
sq=$(printf "\047")
while IFS= read -r line || [[ -n "$line" ]]; do
  [[ "$line" =~ ^(DB_USER|DB_PASSWORD|DB_HOST|DB_PORT|DB_NAME)=(.*)$ ]] || continue
  key="${BASH_REMATCH[1]}"
  value="${BASH_REMATCH[2]}"
  if ((${#value} >= 2)) && [[ "$value" == \"*\" || "$value" == "$sq"*"$sq" ]]; then
    value="${value:1:${#value}-2}"
  fi
  export "$key=$value"
done < .env
export MYSQL_PWD="$DB_PASSWORD"
client() { command -v mariadb >/dev/null && echo mariadb || echo mysql; }
dumper() { command -v mariadb-dump >/dev/null && echo mariadb-dump || echo mysqldump; }
q() { "$(client)" -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -N -B "$DB_NAME" -e "$1"; }
case "$mode" in
  storage-bytes) [[ -d storage ]] && du -sb storage | cut -f1 || echo 0 ;;
  storage-stats) [[ -d storage ]] && find storage -type f -printf "%s\n" | awk "{n++; s+=\$1} END {print n+0, s+0}" || echo "0 0" ;;
  migrations) q "SELECT migration_name FROM _prisma_migrations WHERE finished_at IS NOT NULL AND rolled_back_at IS NULL ORDER BY migration_name" ;;
  count) q "SELECT COUNT(*) FROM \`$1\`" ;;
  dump)
    # 取り込み用のマイグレーション用ユーザーは LOCK TABLES 権限を持たないので、ロック文を書かせない（#252）。
    "$(dumper)" -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" --single-transaction --no-tablespaces --skip-add-locks \
      --no-create-info --skip-triggers --complete-insert \
      --ignore-table="$DB_NAME._prisma_migrations" "$DB_NAME" ;;
esac
'
remote() {
  local runner=(bash -s --)
  [[ -n "$VPS_RUN_AS" ]] && runner=(sudo -n -u "$VPS_RUN_AS" bash -s --)
  # shellcheck disable=SC2029
  ssh "$VPS" "$(printf '%q ' "${runner[@]}" "$VPS_DIR" "$@")" <<<"$REMOTE_SCRIPT"
}

# サブPC側の本番DB（マイグレーション用ユーザー＝本番DBだけに DML/DDL を持つ）。
{ read -r MIG_USER; read -r MIG_PASSWORD; read -r MIG_HOST; read -r MIG_PORT; read -r DB_NAME; } < <(python3 -I -c '
import sys, urllib.parse
u = urllib.parse.urlparse(sys.argv[1])
for v in (urllib.parse.unquote(u.username or ""), urllib.parse.unquote(u.password or ""), u.hostname or "127.0.0.1", u.port or 3306, (u.path or "").lstrip("/")):
    print(v)
' "${MIGRATE_DATABASE_URL:?shared/.env に MIGRATE_DATABASE_URL がありません}")
local_q() { MYSQL_PWD="$MIG_PASSWORD" mysql -h "$MIG_HOST" -P "$MIG_PORT" -u "$MIG_USER" -N -B "$DB_NAME" -e "$1"; }

step() { printf '\n== %s\n' "$*"; }

if [[ "$PRESEED" == false ]]; then
  step "本番DBが開発用の接続から切り離されているか"
  bash "$ROOT_DIR/deploy/subpc/db-safety-check.sh"

  step "VPS 版が止まっているか（$VPS_URL）"
  if curl -fsS --max-time 10 -o /dev/null "${VPS_URL%/}/api/app-version" 2>/dev/null; then
    echo "VPS 版がまだ応答しています。VPS のアプリを止めてから流し直してください（書き込みが続くとダンプ後の操作が失われる）" >&2
    exit 1
  fi
  echo "OK: 応答なし"

  step "サブPCの本番が用意されているか"
  [[ -d "$CURRENT_LINK/node_modules" ]] || { echo "本番のリリースがありません。先に deploy/subpc/deploy.sh を流してください" >&2; exit 1; }
  existing="$(local_q 'SELECT (SELECT COUNT(*) FROM `User`) + (SELECT COUNT(*) FROM `Video`)')"
  [[ "$existing" == "0" ]] || { echo "サブPCの本番DBにデータがあります（User+Video=$existing）。取り込みは空のDBにだけ行います" >&2; exit 1; }

  step "適用済みマイグレーションが一致するか"
  remote_migrations="$(remote migrations)"
  local_migrations="$(local_q "SELECT migration_name FROM _prisma_migrations WHERE finished_at IS NOT NULL AND rolled_back_at IS NULL ORDER BY migration_name")"
  if [[ "$remote_migrations" != "$local_migrations" ]]; then
    echo "一致しません。VPS とサブPCを同じ版にしてから流してください:" >&2
    diff <(echo "$remote_migrations") <(echo "$local_migrations") >&2 || true
    exit 1
  fi
  echo "OK: $(wc -l <<<"$local_migrations") 件一致"
fi

step "ディスクの空き"
remote_bytes="$(remote storage-bytes)"
mkdir -p "$LOCAL_STORAGE"
local_bytes="$(du -sb "$LOCAL_STORAGE" | cut -f1)"
avail_bytes="$(df --output=avail -B1 "$LOCAL_STORAGE" | tail -n1 | tr -d ' ')"
need_bytes=$((remote_bytes - local_bytes + DISK_MARGIN_BYTES))
printf 'VPS の storage: %s / 写し済み: %s / 空き: %s\n' \
  "$(numfmt --to=iec "$remote_bytes")" "$(numfmt --to=iec "$local_bytes")" "$(numfmt --to=iec "$avail_bytes")"
((avail_bytes >= need_bytes)) || { echo "空きが足りません（余白 5GiB 込みで $(numfmt --to=iec "$need_bytes") 必要）" >&2; exit 1; }

step "動画ファイルの rsync"
rsync_opts=(-a --partial --info=stats1,progress2)
[[ "$DRY_RUN" == true ]] && rsync_opts+=(--dry-run)
# 本番の移行では VPS 側で消えたファイルも消す（下見との間に完全削除されたもの）。置き場は専用なので安全。
[[ "$PRESEED" == false ]] && rsync_opts+=(--delete)
rsync_path=()
[[ -n "$VPS_RUN_AS" ]] && rsync_path=(--rsync-path "sudo -n -u $VPS_RUN_AS rsync")
rsync "${rsync_opts[@]}" "${rsync_path[@]}" "$VPS:$VPS_DIR/storage/" "$LOCAL_STORAGE/"

if [[ "$PRESEED" == true ]]; then
  echo
  echo "下見の rsync が終わりました。VPS のアプリを止めてから --preseed なしで流してください。"
  exit 0
fi
if [[ "$DRY_RUN" == true ]]; then
  echo
  echo "確認はすべて通りました（--dry-run のため取り込みはしていません）。"
  exit 0
fi

step "DB の取り込み"
dump_dir="$STATE_DIR/migrate"
mkdir -p "$dump_dir"
chmod 700 "$dump_dir"
dump_file="$dump_dir/vps-data-$(date +%Y%m%d-%H%M%S).sql"
# MariaDB 11 のダンプは先頭に MySQL が解釈できない sandbox 指定（/*M!999999...*/）を書くので落とす。
(umask 077 && remote dump | sed '/^\/\*M!999999/d' >"$dump_file")
systemctl --user stop clip-hive.service || true
MYSQL_PWD="$MIG_PASSWORD" mysql -h "$MIG_HOST" -P "$MIG_PORT" -u "$MIG_USER" "$DB_NAME" <"$dump_file"
echo "取り込みました（ダンプ: $dump_file）"

step "照合"
mismatch=0
mapfile -t tables < <(local_q "SELECT table_name FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name <> '_prisma_migrations' ORDER BY table_name")
for table in "${tables[@]}"; do
  r="$(remote count "$table")"
  l="$(local_q "SELECT COUNT(*) FROM \`$table\`")"
  status="OK"
  [[ "$r" == "$l" ]] || { status="NG"; mismatch=1; }
  printf '%-4s %-24s VPS=%s サブPC=%s\n' "$status" "$table" "$r" "$l"
done

read -r remote_files remote_sum < <(remote storage-stats)
read -r local_files local_sum < <(find "$LOCAL_STORAGE" -type f -printf '%s\n' | awk '{n++; s+=$1} END {print n+0, s+0}')
status="OK"
[[ "$remote_files" == "$local_files" && "$remote_sum" == "$local_sum" ]] || { status="NG"; mismatch=1; }
printf '%-4s %-24s VPS=%s件/%sB サブPC=%s件/%sB\n' "$status" "storage" "$remote_files" "$remote_sum" "$local_files" "$local_sum"

missing=0
while IFS= read -r key; do
  [[ -z "$key" ]] && continue
  [[ -f "$LOCAL_STORAGE/$key" ]] || { missing=$((missing + 1)); echo "  ファイルが無い: $key"; }
done < <(local_q "SELECT storageKey FROM \`Video\` WHERE storageDriver = 'LOCAL' AND storageKey IS NOT NULL")
status="OK"
((missing == 0)) || { status="NG"; mismatch=1; }
printf '%-4s %-24s 見つからない=%s\n' "$status" "Video のファイル" "$missing"

if ((mismatch)); then
  echo
  echo "照合で差異が出たため、サブPCの本番は起動していません。原因を直してから、DB を空にして流し直してください。" >&2
  exit 1
fi

systemctl --user start clip-hive.service
echo
echo "移行が完了し、サブPCの本番を起動しました。VPS の DB と storage/ は切り戻し先として残しています。"
