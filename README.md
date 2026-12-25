# clip-hive

動画URLと動画ファイルを一元管理する個人向けPWAアプリ。タイトル・タグ・動画時間・備考を登録し、タグで絞り込み・検索できる。

## 技術スタック

- Next.js 16 (App Router) + React 19 + TypeScript
- Tailwind CSS v4 + shadcn/ui (Radix UI)
- Prisma + MariaDB/MySQL
- Supabase Auth (Google OAuth、本人のみアクセス可)
- next-pwa (PWA対応)
- AWS SDK for S3 (`@aws-sdk/client-s3` / `@aws-sdk/lib-storage`) — 外部ストレージ(S3互換)保存用

## セットアップ

### 前提

- Node.js >= 20.19.0
- MySQL/MariaDB がローカルで起動していること

### 手順

```bash
npm install

# .env.local を作成（DB/Supabase/Storage の値を編集する）
npm run env:init

# .env.local の DATABASE_URL に基づき DB・ユーザーを作成
npm run db:setup

# マイグレーション適用
npm run db:migrate:dev

# 開発サーバー起動
npm run dev
```

### 認証（Supabase Auth + Google）

ログインは他アプリと共通の Supabase プロジェクト経由の Google OAuth で行う。開発用と本番用で Supabase プロジェクトを分けているため、ローカルでは**開発用**プロジェクトの値を `.env.local` に直接書く（1Password への依存を避けるため）。

| 環境変数 | 内容 |
| --- | --- |
| `NEXT_PUBLIC_SUPABASE_URL` | Supabase の project-url |
| `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY` | Supabase の publishable key（`service_role` キーは使わない・置かない） |
| `ACCESS_API_URL` | （任意）StatusHub の判定APIの宛先。未設定なら本番の StatusHub。開発で別の宛先へ向けるときだけ使う |
| `SHARED_TOKEN_API_SECRET`・`ISSUE_DECK_URL` | 判定APIのアプリ別トークン（issue-deck の共有トークン `CLIP_HIVE_ACCESS_APP_TOKEN`）を読むための値。**読めないと全員拒否** |
| `AUTH_SECRET` | PWA起動時の簡易PIN認証で使う Cookie の署名鍵 |

開発用 Supabase プロジェクトの Redirect URLs に `http://localhost:3000/auth/callback**` を登録しておく（本番は `https://<本番ドメイン>/auth/callback**`）。
アプリは戻り先を `/auth/callback?next=…` で渡すため、末尾の `**` が無いと一致せず、Supabase が Site URL へ戻してログインできない。

認証まわりの実体は次の通り。

| パス | 役割 |
| --- | --- |
| `src/proxy.ts` → `src/lib/supabase/proxy-session.ts` | 全リクエストでセッションを更新・検証し、未ログインを `/auth/signin` へ差し戻す。PIN認証もここで判定する |
| `src/app/auth/google/route.ts` | Google ログインを開始する（サーバー側で認可URLを組み立てて302） |
| `src/app/auth/callback/route.ts` | 認可コードをセッションへ交換し、StatusHub の共通アクセス設定による許可判定（`src/lib/access/`）と `User.supabaseUserId` の紐付けを行う |
| `src/app/auth/signout/route.ts` | ログアウト（POST） |
| `src/lib/auth-user.ts` | `getCurrentUser()` / `requireUserId()`。proxy が検証済みの Supabase ユーザーIDをヘッダー経由で受け取り、DB のユーザーを引く |

JWT の検証は `supabase.auth.getUser()` が Supabase 側で行う（自前でデコードしない）。ログイン後の画面はすべて `src/proxy.ts` の背後にあり、`/api/*` は各ルートハンドラが `requireUserId()` で 401 を返す。

PWA起動時の簡易PIN認証（#8）の検証済みCookieは、**Supabase のユーザーID**で署名する。判定を行う `src/proxy.ts` は Edge で動くため Prisma を呼べず、clip-hive 内部の `User.id` を知り得ないため。Cookie を発行する `src/app/actions/pin.ts` 側も `getCurrentUser().supabaseUserId` を渡すこと（`user.id` を渡すと proxy 側の照合が必ず失敗し、PIN入力から先へ進めなくなる）。

## 主なスクリプト

| コマンド | 内容 |
| --- | --- |
| `npm run dev` | 開発サーバー起動 |
| `npm run build` | 本番ビルド（`prisma generate` を含む） |
| `npm run lint` | ESLint |
| `npm run typecheck` | 型チェック（`tsc --noEmit`） |
| `npm run db:setup` | `.env.local` の `DATABASE_URL` から DB・ユーザーを作成 |
| `npm run db:migrate:dev` | 開発用マイグレーション適用 |
| `npm run db:migrate:deploy` | 本番用マイグレーション適用 |
| `npm run db:studio` | Prisma Studio 起動 |

## ディレクトリ構成

```
src/
├── app/            # ルーティング（App Router）、API ルート、認証ページ
├── components/     # UI コンポーネント（ui/ 含む）
├── lib/            # DB クライアント、ストレージ抽象化層、バリデーション等
└── types/          # 型定義
prisma/             # スキーマ・マイグレーション
scripts/            # 開発・DBセットアップ用スクリプト
deploy/             # 本番（subpc/: サブPCのunit・配備スクリプト。ecosystem.config.js は旧VPS版のPM2設定）
```

## データモデル

- `Video`: 動画本体（タイトル・登録方式(URL/FILE)・URL・保存先情報・動画時間(秒)・備考・タグ）
- `Tag`: ユーザーごとのタグ辞書。名前で一意（`@@unique([userId, name])`）
- 動画時間はDBには秒(Int)で保持し、UI上は分単位（小数可）で入出力する
- 削除はゴミ箱方式（`Video.deletedAt` による論理削除）。ゴミ箱から「完全削除」した場合のみ、実ファイルとDBレコードを完全に削除する
- 同一ユーザー内でのURL重複登録は禁止（`@@unique([userId, url])`）。動画ファイルのハッシュ値による重複判定は行わない

## 保存先ストレージ（LOCAL / S3互換）

`STORAGE_DRIVER` 環境変数でアップロード時の保存先を切り替える。

- `LOCAL`（既定）: サーバーのディスク（`STORAGE_LOCAL_DIR`、既定 `./storage`）に保存
- `S3`: S3互換ストレージ（Cloudflare R2 / MinIO 等）に保存。`S3_ENDPOINT` / `S3_REGION` / `S3_BUCKET` / `S3_ACCESS_KEY_ID` / `S3_SECRET_ACCESS_KEY` / `S3_FORCE_PATH_STYLE` を設定する

アップロード済みの動画は、アップロード時点のドライバを `Video.storageDriver` に記録しているため、`STORAGE_DRIVER` を後から切り替えても既存ファイルの取得先を見失わない（新規アップロード分のみ新しいドライバに保存される。既存ファイルの移行は別途手動対応が必要）。

## 容量制限

`STORAGE_QUOTA_GB`（既定20GB）で合計保存容量の上限を設定する。上限を超えるアップロードは拒否される。現時点では管理画面からの変更には対応しておらず、環境変数の変更のみで調整する。

## 大きな動画のアップロード（時間・サイズの上限）

30分尺の動画は数GBになり、転送だけで数分かかる。上限は次の4か所で決まり、**一番小さい値が実際の上限**になる（#5）。

| 場所 | 設定 | 現在の値 |
|---|---|---|
| Node（`http.Server`） | `requestTimeout` | 30分（`deploy/http-timeouts.cjs`。`HTTP_REQUEST_TIMEOUT_MS` で変更可、`0` で無制限） |
| Next.js（middleware） | `experimental.proxyClientMaxBodySize` | 5GB（`next.config.mjs`） |
| `tailscale serve`（本番のみ） | — | 設定項目なし（#240 でVPSのApacheから移行） |
| アプリ | `STORAGE_QUOTA_GB` | 20GB |

Node の `requestTimeout` は既定で5分（リクエスト開始からボディを受け取り終えるまでの上限）だが、`next start` にこれを設定するオプションは無く、`next.config.mjs` にも項目が無い。カスタムサーバー（`server.js`）へ置き換えずに済ませるため、`deploy/http-timeouts.cjs` を `node --require` で読み込み、`http.createServer()` に `requestTimeout` を渡している。本番は `deploy/subpc/clip-hive.service` の `ExecStart`、開発は `NODE_OPTIONS`（`scripts/dev.sh`）から読み込む。

**生成後に `server.requestTimeout = ...` と代入しても効かない**（値は読み出せるが、期限切れ判定には生成時に渡した値が使われる）。必ず `http.createServer()` のオプションとして渡すこと。

## PWA / オフライン対応

`next-pwa` により、動画一覧・タグ一覧のAPIレスポンスをNetwork Firstでキャッシュしており、オフライン時も直近取得した一覧・タグ検索を閲覧できる。動画ファイル自体（ダウンロード・再生）はオンライン時のみ利用可能。

## 本番（サブPC・tailnet限定）

本番はサブPCで動かし、**Tailscale に入った端末（スマホ・PC・iPad）からだけ**開ける（#240。以前はVPS）。
インターネットへは公開しない。

| 項目 | 値 |
| --- | --- |
| URL | `https://subpc.<tailnet>.ts.net:<公開ポート>`（`tailscale serve` が tailnet の証明書で HTTPS を終端） |
| 常駐 | `clip-hive.service`（user unit。`127.0.0.1:3108` で待ち受け） |
| 配備 | `clip-hive-deploy.timer`（5分ごと）→ `deploy/subpc/deploy.sh` |
| 置き場 | `~/srv/clip-hive/`（`repo/` clone・`releases/<タグ>/`・`current`・`shared/.env`・`shared/storage/`） |
| DB | サブPCの MySQL の `app_clip_hive_prod`。アプリ用（CRUDのみ）とマイグレーション用（DDL）の専用ユーザー |
| unit の実体 | `deploy/subpc/`。どれを有効にするかと `tailscale serve` の設定は `guchi-apps/subpc` の `setup.sh` が持つ |

### 配備の流れ

1. developからmainへのリリースPRをマージすると、`deploy.yml` が `v<version>` タグとGitHub Releaseを作る
   （**VPSへのデプロイはもう行わない**。このワークフローの成功は「タグを作れた」ことしか意味しない）
2. サブPCのタイマーが新しいタグに気づき、`deploy.sh` が展開→`npm ci`→ビルド→`prisma migrate deploy`
   （マイグレーション用ユーザー）→ `current` の切り替え→再起動→ `/api/app-version` の SHA 照合まで行う
3. 結果はタグのコミットの commit status `clip-hive/subpc-deploy` と Signaly に出る。照合に失敗すると
   直前の版へ戻す（**マイグレーションは戻らない**）

失敗したタグは `~/srv/clip-hive/state/failed/` に印を付け、タイマーからは作り直さない。原因を直したら:

```bash
~/srv/clip-hive/repo/deploy/subpc/deploy.sh --retry v1.2.3   # 失敗したタグをもう一度
~/srv/clip-hive/repo/deploy/subpc/deploy.sh --tag v1.2.2     # 前の版へ切り戻す
journalctl --user -u clip-hive-deploy.service -u clip-hive.service -n 100
```

### 初回の用意（サブPC）

```bash
mkdir -p ~/srv/clip-hive/shared ~/srv/clip-hive/state
git clone https://github.com/guchi-apps/clip-hive.git ~/srv/clip-hive/repo
install -m 600 ~/srv/clip-hive/repo/deploy/subpc/env.example ~/srv/clip-hive/shared/.env
# shared/.env を埋める（本番Supabase・AUTH_SECRET・SHARED_TOKEN_API_SECRET などは 1Password の apps/clip-hive と同じ値）
~/srv/clip-hive/repo/deploy/subpc/setup-db.sh          # 本番DBと専用ユーザー（sudo mysql）
~/srv/clip-hive/repo/deploy/subpc/deploy.sh            # 最新タグを配備（スキーマもここで作られる）
```

unit の配置・有効化と `tailscale serve --bg --https=<公開ポート> http://127.0.0.1:3108` は `guchi-apps/subpc`
の `setup.sh` で行う（443 には相乗りしない）。本番 Supabase の Redirect URLs に
`https://subpc.<tailnet>.ts.net:<公開ポート>/auth/callback**` を追加する（末尾の `**` が必要）。

### 本番DBを開発用の接続から切り離す

開発用DBと同じ MySQL に同居するため、**全体権限（`*.*`）を持つユーザーや、パスワードで入れる root で
接続している開発環境があると、開発中の誤操作が本番DBに届く**。`deploy/subpc/db-safety-check.sh` が
次を確かめ、残っていれば移行を止める。

- root が `auth_socket` 以外（パスワード）で入れない
- root・MySQL 内部アカウント以外に全体権限を持つユーザーがいない（clip-hive の開発用は `npm run db:setup` を流し直せば外れる）
- 本番の2ユーザー以外に本番DBへの権限が無い

### VPS からの移行（#240）

DBのダンプと `storage/` のコピーは別々の時点になるため、**VPS のアプリを止めてから**取る。

```bash
cd ~/srv/clip-hive/repo
scripts/migrate-from-vps.sh --vps <ssh先> --preseed                       # 下見（VPS稼働中のまま動画を写す）
# VPS の clip-hive を止める（pm2 stop clip-hive）
scripts/migrate-from-vps.sh --vps <ssh先> --vps-url https://<VPS版のURL> --dry-run
scripts/migrate-from-vps.sh --vps <ssh先> --vps-url https://<VPS版のURL>
```

本番の移行では、DB分離の検査・VPS停止の確認・適用済みマイグレーションの一致・本番DBが空であることを
確かめてから、差分の rsync（`--delete`）とデータの取り込みを行い、テーブルごとの件数・ファイル数と
合計サイズ・`Video` が指すファイルの有無を照合する。一致したときだけサブPCの本番を起動する。
**VPS の DB と `storage/` は切り戻し先として残す**（削除は後日判断する）。

## デプロイに使う値の管理（1Password）

本番の値はサブPCの `~/srv/clip-hive/shared/.env`（chmod 600・Git管理外）に置く。1Password の `apps/clip-hive`
は「人が管理する唯一の正」として残し、実行時には呼び出さない。

`.github/secrets-manifest.tsv` と `scripts/sync-github-secrets.sh` は VPS 版のデプロイ用に GitHub へ値を
配っていたもので、VPS 版の撤去までは残している。
