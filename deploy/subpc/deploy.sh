#!/usr/bin/env bash
# サブPC本番のプル型デプロイ（#240）。clip-hive-deploy.timer が数分ごとに起こす。
#
# サブPCの self-hosted ランナーは guchi-apps/subpc の main 専用で、このリポジトリからは使えない。
# そのため GitHub から押し込むのではなく、サブPCが最新の v* タグ（deploy.yml が main へのマージで
# 作る）を取りに行く。結果は commit status（clip-hive/subpc-deploy）と Signaly へ返す。
#
# 使い方:
#   deploy.sh                 最新タグが未デプロイなら配備する（タイマーからの通常経路）
#   deploy.sh --retry <タグ>  失敗の印を外して、そのタグを配備し直す
#   deploy.sh --tag <タグ>    最新ではなく指定したタグを配備する（切り戻し用）
#
# 終了コード: 0=配備した／何もしなかった、75=失敗を検知して報告済み（unit は成功扱いにして
# OnFailure の二重通知を避ける）、それ以外=想定外の失敗（OnFailure が通知する）。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deploy/subpc/lib.sh
. "$SCRIPT_DIR/lib.sh"

HANDLED_FAILURE=75
KEEP_RELEASES=3
# 起動の照合を待つ秒数（試験では短くして失敗経路を確かめられる）
VERIFY_TIMEOUT_SECONDS="${VERIFY_TIMEOUT_SECONDS:-120}"

mode="latest"
target_tag=""
case "${1:-}" in
  "") ;;
  --retry | --tag)
    mode="${1#--}"
    target_tag="${2:?$1 にはタグ（例: v1.2.0）を指定してください}"
    ;;
  *)
    echo "usage: deploy.sh [--retry <tag> | --tag <tag>]" >&2
    exit 2
    ;;
esac

mkdir -p "$RELEASES_DIR" "$STATE_DIR/failed"

# タイマーと手動実行が重ならないようにする。走っていれば何もせず抜ける。
exec 9>"$STATE_DIR/deploy.lock"
if ! flock -n 9; then
  log "別のデプロイが実行中のため終了します"
  exit 0
fi

[[ -d "$REPO_DIR/.git" ]] || { log "clone がありません: $REPO_DIR（README の初回手順を参照）"; exit 1; }
load_env

git -C "$REPO_DIR" fetch --quiet --force --tags origin

if [[ -z "$target_tag" ]]; then
  # プレリリース（v1.2.0-rc.1 など）は自動では配備しない。必要なら --tag で明示する。
  target_tag="$(git -C "$REPO_DIR" tag -l 'v*' --sort=-v:refname | grep -v -- '-' | head -n1 || true)"
  [[ -n "$target_tag" ]] || { log "v* タグがありません"; exit 0; }
fi
git -C "$REPO_DIR" rev-parse -q --verify "refs/tags/$target_tag" >/dev/null \
  || { log "タグがありません: $target_tag"; exit 1; }

deployed_tag="$(cat "$STATE_DIR/deployed" 2>/dev/null || true)"
failed_mark="$STATE_DIR/failed/$target_tag"

if [[ "$mode" == "latest" && "$target_tag" == "$deployed_tag" ]]; then
  exit 0
fi
if [[ "$mode" == "latest" && -e "$failed_mark" ]]; then
  # 失敗したタグを数分ごとに作り直すと、ビルドで CPU とディスクを食い続けたうえ毎回通知が飛ぶ。
  log "$target_tag は失敗済みのため再ビルドしません（deploy.sh --retry $target_tag で再実行）"
  exit 0
fi
[[ "$mode" == "retry" ]] && rm -f "$failed_mark"

sha="$(git -C "$REPO_DIR" rev-list -n1 "$target_tag")"
release_dir="$RELEASES_DIR/$target_tag"
build_dir="$release_dir.building"
previous_release="$(readlink "$CURRENT_LINK" 2>/dev/null || true)"
port="${PORT:-3108}"
step="準備"
swapped=false

fail() {
  local reason="$1"
  trap - ERR
  log "失敗: $reason"
  # 入れ替え後に失敗したら、直前の版へ戻して動いている状態を保つ。
  # **マイグレーションは戻らない**（適用済みのスキーマで旧版が動く）。破壊的な変更を含む版は
  # 切り戻しではなく修正版の配備で直す。
  if [[ "$swapped" == true && -n "$previous_release" && -d "$previous_release" ]]; then
    ln -sfn "$previous_release" "$CURRENT_LINK.new" && mv -T "$CURRENT_LINK.new" "$CURRENT_LINK"
    systemctl --user restart clip-hive.service || true
    reason="$reason（直前の版 $(basename "$previous_release") へ戻しました）"
  fi
  rm -rf "$build_dir"
  printf '%s\n' "$reason" >"$failed_mark"
  set_commit_status "$sha" failure "サブPCへの配備に失敗: $reason"
  notify_signaly failure "デプロイ $target_tag 失敗" \
    "$reason
再実行: deploy/subpc/deploy.sh --retry $target_tag（ログ: journalctl --user -u clip-hive-deploy.service）"
  exit "$HANDLED_FAILURE"
}
trap 'fail "$step で失敗しました（行 $LINENO）"' ERR

log "$target_tag ($sha) を配備します"
set_commit_status "$sha" pending "サブPCへ配備中"

step="展開"
rm -rf "$build_dir"
mkdir -p "$build_dir"
git -C "$REPO_DIR" archive "$target_tag" | tar -x -C "$build_dir"
# Next.js は起動時とビルド時にカレントの .env を読む（NEXT_PUBLIC_* はビルドで埋め込まれる）。
ln -s "$ENV_FILE" "$build_dir/.env"
# 稼働版の照合に使う SHA（/api/app-version）。リリースごとに違うので共有の .env には書かない。
printf 'APP_COMMIT_SHA=%s\n' "$sha" >"$build_dir/.env.production.local"

step="依存のインストール"
# load_env が shared/.env の NODE_ENV=production を export するため、指定しないと npm ci が
# ビルドに要る devDependencies を省く（#245）。
(cd "$build_dir" && npm ci --include=dev --no-audit --no-fund)

step="ビルド"
(cd "$build_dir" && NODE_ENV=production npm run build:ci)

step="マイグレーション"
# DDL は本番DBだけに権限を持つマイグレーション用ユーザーで行う（アプリ用ユーザーは CRUD のみ）。
(cd "$build_dir" && DATABASE_URL="${MIGRATE_DATABASE_URL:-$DATABASE_URL}" npx prisma migrate deploy)

step="切り替え"
rm -rf "$release_dir"
mv "$build_dir" "$release_dir"
ln -sfn "$release_dir" "$CURRENT_LINK.new"
mv -T "$CURRENT_LINK.new" "$CURRENT_LINK"
swapped=true
systemctl --user restart clip-hive.service

step="稼働版の照合"
# HTTP 200 だけでは旧版が応答しているのと区別できないため、SHA の一致まで待つ。
deadline=$((SECONDS + VERIFY_TIMEOUT_SECONDS))
running_sha=""
while ((SECONDS < deadline)); do
  running_sha="$(curl -fsS --max-time 5 "http://127.0.0.1:$port/api/app-version" 2>/dev/null \
    | python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("sha") or "")' 2>/dev/null || true)"
  [[ "$running_sha" == "$sha" ]] && break
  sleep 3
done
[[ "$running_sha" == "$sha" ]] || fail "起動後 ${VERIFY_TIMEOUT_SECONDS} 秒以内に稼働版が $target_tag にならなかった（応答: ${running_sha:-なし}）"

trap - ERR
printf '%s\n' "$target_tag" >"$STATE_DIR/deployed"
rm -f "$failed_mark"

# 次回のデプロイを新しい deploy.sh で走らせるため、clone もこのタグへ合わせる
# （git は書き換えるファイルを新しい inode で作るので、実行中のこのスクリプトは壊れない）。
git -C "$REPO_DIR" checkout --quiet --detach "$target_tag" || log "clone を $target_tag へ合わせられませんでした"

# 古いリリースを消す（稼働中と直前のものは残る）。
mapfile -t old_releases < <(ls -1dt "$RELEASES_DIR"/v* 2>/dev/null | grep -v '\.building$' | tail -n +$((KEEP_RELEASES + 1)))
for dir in "${old_releases[@]}"; do
  [[ "$dir" == "$(readlink "$CURRENT_LINK")" ]] && continue
  rm -rf "$dir"
done

set_commit_status "$sha" success "サブPCで $target_tag が稼働中"
notify_signaly success "デプロイ $target_tag 成功"
log "$target_tag の配備が完了しました"
