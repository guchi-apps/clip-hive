# clip-hive — エージェント向けガイド

動画URLと動画ファイルを一元管理する個人向けPWAアプリ。技術スタック・セットアップ手順は
[README.md](./README.md) を参照する。ここには、エージェント（Claude Code）が守る運用ルールと、
READMEに書かれていない判断基準だけを書く。

**GitHub Actions 上での無人実行は、このリポジトリをチェックアウトしたワークツリーしか参照できない。**
ローカル実行ではユーザー個人環境のグローバルルール（`~/.claude/CLAUDE.md`）も読み込まれるが、
無人実行では読み込まれない。したがって無人実行でも守られる必要があるルールは、このファイルに
明文化しておく必要がある。

## 検証コマンド

| 目的 | コマンド |
|---|---|
| Lint | `npm run lint` |
| 型チェック | `npm run typecheck` |
| ビルド | `npm run build:ci` |
| 単体テスト | `npm run test:unit` |
| マイグレーション適用 | `npm run db:migrate:deploy` |

`npm test` は `lint && typecheck` の別名で、テストは動かない。自動テストは `test:unit`
（`node --test src/lib/supabase/sign-out.test.ts`）として別に存在し、`npm test` には含まれない。
テストを追加・変更したときは `npm run test:unit` を別に実行する。`npm run build` と `npm run build:ci` は同じ内容（`prisma generate && next build --webpack`）で、
どちらもラッパーを通さないため無人実行から使える。

`npm run dev` は `scripts/dev.sh` 経由で `scripts/ensure-mysql.sh` を呼び、ローカルの MySQL/MariaDB と
`.env.local` を要求する。**無人実行では使えない。**

## マイグレーションを生成したとき

`prisma migrate dev` / `prisma migrate diff --script` は生成したSQLを **stdout** へ書き出す。
`prisma.config.ts` で読み込んでいる dotenv も v17 から案内文を stdout へ出すため、
`quiet: true` を外すと案内文が `migration.sql` の1行目に混ざり、本番の
`prisma migrate deploy` が構文エラー（MariaDB 1064 → P3018）で落ちる（#72）。

生成した `migration.sql` は `head -1` が `--` か `CREATE` / `ALTER` 等で始まっていることを
確認してからコミットする。

## 本番はサブPCで動かし、tailnet内だけに出す（#240）

以前はVPS（app-deploy-gate 経由。#207）で動かしていたが、#240 でアプリ・DB・動画ファイルをサブPCへ移した。
手順と置き場は README「本番（サブPC・tailnet限定）」が正。エージェントが判断を誤りやすい点だけ書く。

- **`deploy.yml` はタグとReleaseを作るだけ。** 配備はサブPCの `clip-hive-deploy.timer` が `deploy/subpc/deploy.sh` で
  行う（サブPCの self-hosted ランナーは `guchi-apps/subpc` 専用で、ここからは使えない）。配備の成否は
  commit status `clip-hive/subpc-deploy` と Signaly で見る。`deploy.yml` が緑でも配備できたとは限らない
- **`deploy.sh` はタグの中身で動く**（clone を配備したタグへ合わせ、次回はその版の `deploy.sh` が走る）。
  `deploy/subpc/` を変えたときは、リリース後の最初の配備は**旧版の `deploy.sh`** が新しいタグを配備する点に注意する
- 本番DBはアプリ用（CRUDのみ）とマイグレーション用（DDL）の専用ユーザーに分け、`prisma migrate deploy` は
  `MIGRATE_DATABASE_URL` で行う（VPS時代の #86 と同じ考え方）
- **開発用DBと同じ MySQL に本番DBが同居する。** 開発用ユーザーへ `*.*` の権限を付けない・開発環境の
  `DATABASE_URL` に root を書かない。`scripts/setup-db.sh` はDB単位とシャドウDBのパターン
  （`prisma\_migrate\_shadow\_db\_%`）にだけ権限を付ける。検査は `deploy/subpc/db-safety-check.sh`
- 動画の保存先は `~/srv/clip-hive/shared/storage`（`STORAGE_LOCAL_DIR`）。**リリースのディレクトリに置かない**
  （古いリリースは消されるため）
- unit の実体は `deploy/subpc/` に置き、有効化と `tailscale serve` の設定は `guchi-apps/subpc` の `setup.sh` が持つ
  （443 には相乗りしない。`_docs` の subpc-ops.md）
- `deploy/ecosystem.config.js`・`.github/secrets-manifest.tsv`・`scripts/sync-github-secrets.sh` は旧VPS版のもの。
  VPS版の撤去が済むまで残している

## マルチエージェント運用

Issueの計画・実装は issue-deck から起動するホスト上のセッションで行う。**`@claude` コメントを起点とする
GitHub Actions でのIssue実装は廃止されている**（issue-deck#4680）。GitHub Actions で無人実行するのは、
developへのPRの自動レビュー・CI修復・コンフリクト解消・レビュー指摘の修正など（`claude-*.yml`）。
ワークフローの実体は `guchi-apps/issue-deck` にあり、このリポジトリの `.github/workflows/` には
`uses:` で参照する薄い caller だけを置いている。参照する共有ワークフローのタグは
`.github/workflows/` の `uses:` を正とする（このファイルにはタグ名を書かない。タグを上げるたびに
書き換えが必要になり、齟齬が再発するため）。

設計・運用の詳細は issue-deck 側を参照する。

- 進捗管理の設計: [progress-status-architecture.md](https://github.com/guchi-apps/issue-deck/blob/main/docs/progress-status-architecture.md)
- Actionsでの実装の廃止と残る役割: [actions-implementation-retirement.md](https://github.com/guchi-apps/issue-deck/blob/main/docs/actions-implementation-retirement.md)

### ブランチ

- 機能開発: `develop`
- 安定版 / 本番デプロイ: `main`（マージ時に GitHub Actions がタグを作り、サブPCが取りに行って配備する）

Issue専用ブランチは `develop` から作成し、ブランチ名は **`issue-<Issue番号>`** とする（例: `issue-21`）。
ワークフローはブランチ名から対象Issueを特定するため、**この命名規約に従わないブランチはすべて対象外**になる。

デフォルトブランチは `develop` にしておく。`issues`・`workflow_run`・`schedule` などのイベントは
デフォルトブランチのワークフロー定義で起動するため、`main` にすると develop の変更が反映されない。

### Issueの進捗

**進捗は GitHub Projects の Status で管理する。進捗ラベルは存在しない**
（issue-deck#1010 / #991 Phase 5 で `01.wip`〜`09.main` を廃止した）。

1. `Ready` — 未着手
2. `Planning` — 計画検討中（`21.plan-required` 選択時のみ経由）
3. `Implementation` — 実装中
4. `Develop PR` — developへPR作成・マージ中
5. `Develop` — developへマージ完了（main未反映）
6. `Release` — mainへPR作成・マージ中
7. `Done` — mainへマージ完了。この時点でissueをcloseする

**`gh issue edit` で進捗を進めることはできない。** Status を書けるのは issue-deck だけで、
ワークフローは進捗報告API（`POST /api/progress`）へ報告する。ブランチのpush・PR作成・PRマージを
トリガーに自動で遷移するため、エージェントが自分で進捗を動かす必要はない。

### リリース（develop→main）

**リリースは issue-deck の公開画面の「公開する」だけで行う**（issue-deck#5712・#5713）。issue-deck が次の順に進め、
本番反映の確認まで終える。詳細は issue-deck の
[release.md](https://github.com/guchi-apps/issue-deck/blob/main/docs/multi-agent/release.md)「公開フロー」を参照する。

1. develop の先端を固定して、リリースブランチ `release/<番号>` と main 向けのPRを作る
2. 点検（コンフリクト・CI・統合ビルド・全体レビュー・公開前の前提）を行う
3. 点検に合格すると `.github/workflows/release-flow-version.yml` が起動し、版上げと更新履歴の1コミットを
   リリースブランチへ積む。版の上げ幅と更新履歴の文面は差分から判定される
4. 最終確認に合格すると issue-deck がPRを自動でマージする。**手動ではマージしない**
5. `deploy.yml` が `v<version>` タグを作り、サブPCのタイマーが配備する。commit status
   `clip-hive/subpc-deploy` の成功を確かめたあと、main を develop へ戻す

版上げでは `scripts/version-changelog.mjs` が `src/lib/changelog.ts` の先頭へ新バージョンのエントリを差し込む
（画面で体感できる変更が無いと判定されたときは差し込まない）。**版上げ用のPRは作られず、マージも自動のため、
文面を直す場合は公開後に develop 向けのPRで直す**（利用者が読む文章のため）。

エージェントはこのフローを自分で起動せず、リリースのPRもマージしない。バージョンを手で書き換える必要もない
（`package.json` の `version` は版上げのコミットだけが更新する）。

### 条件を表すラベル（進捗とは別軸）

Status = 今どこにいるか、Label = どんな性質・条件があるか、という役割分担にしている。

| ラベル | 意味 |
|---|---|
| `00.check-user` | ユーザーの確認・指示が必要。どの段階でも併用する |
| `00.qa-answered` | 質問への回答のみ完了（`00.check-user` と常に併用） |
| `11.local` | ローカル（VSCode等）で対応中。付いている間は無人実行を起動しない |
| `21.plan-required` | 実装前に計画を提示し承認を得る |
| `22.merge-confirm-required` | 内容によらず、developへのマージ前に必ず `00.check-user` を付ける |
| `23.preview-required` | PR作成前に開発サーバーでの画面確認を必須にする |
| `24.screenshot-required` | PR作成前にスクリーンショット取得を必須にする |
| `71.manual-step` | エージェントが代行できないユーザー自身の手作業 |

### 自動マージ不可カテゴリ

以下に該当する変更は自動マージせず `00.check-user` を付与してユーザーの確認を待つ。

- 認証・認可（`src/proxy.ts`・`src/lib/supabase/**`・`src/app/auth/**`・`src/lib/auth-user.ts`・`src/lib/allowed-users.ts`）
- DBスキーマ変更・マイグレーション（`prisma/migrations/**`）
- 本番環境の設定（`deploy/**`）
- GitHub Actionsやデプロイ設定（`.github/workflows/**`）
- Secretsや環境変数（`.env*`・`scripts/sync-github-secrets.sh`）
- 課金・決済
- 大規模な依存関係の更新
- `develop` → `main` のマージ

### 実装エージェントの禁止事項

- `main` / `develop` への直接コミット・push
- 他Issueのブランチの編集
- 担当Issue以外の実装（別件を新規Issueとして起票するのはよい）
- 不要なforce push
- 自分が作成したPull Requestの自己マージ

### コミット・PR・コメントの書き方

- コミットメッセージ・PRタイトル・PR本文・issueコメントは**日本語**で書く
- コミットの author は `Claude Code <claude-code@example.com>` にする
- `develop` 宛のPR本文には、対応Issue・実装内容・テスト内容・確認方法・注意点を記載する。
  developマージ時点ではissueをcloseしない運用のため、`closes #番号` / `fixes #番号` は使わず
  `#番号` のみ記載する

### 依存関係の追加

新しい依存関係を追加する前には、必ずユーザーに確認を取る。無人実行では確認相手がいないため、
追加が必要だと判断した場合は追加せずに作業を止め、`00.check-user` を付与したうえで
なぜ必要かをIssueコメントで相談する。

### シークレットの扱い

APIキー・トークン・パスワード等の実シークレットをコミットしない。コミットしてよいのは値を空にした
サンプル（`.env.example`・`.env.local.example`）と、1Passwordの `op://vault/item/field` 形式の参照だけを
書いたテンプレート（`.env.tpl` 等）に限る。実値は `.gitignore` 済みの `.env*` と1Password側、および
GitHubのsecret/variableにのみ置く。

**実行時の1Password呼び出しは行わない**（issue-deck#1307）。GitHub Actions は GitHubの
secret/variable から値を取得する。

**このリポジトリは public。** コード・コミット履歴・Issue・Pull Request・コメントに加え、
GitHub Actions の実行ログとビルド成果物も誰でも閲覧・ダウンロードできる（#51）。以下は
「漏らさない」ためのルールであると同時に、**書いた時点で公開される**という前提でもある。

**PII（個人のメールアドレス・実IP・実ホスト名）もシークレットと同じに扱う。** コードや設定ファイル
だけでなく、Issue・Pull Request・コメント、および `*.example` などのサンプルも対象にする。
サンプルには `you@example.com`・`example.com` のようなダミー値だけを書く。
実際に `.env.local.example` の `ALLOWED_EMAIL` へ個人のGoogleアカウントを書いていたことがあり、
全履歴の書き換えとGitHub Supportへのパージ依頼という重い作業を招いた（#51）。

## ログイン許可はStatusHubの共通アクセス設定で判定する（#184）

ログインを許可するかは StatusHub の判定API（`src/lib/access/`）で決める。**環境変数の許可リストは判定に使わない・フォールバックにもしない**
（判定APIが使えないときに別の許可リストで通すと、StatusHub で取り消した利用者が通ってしまう）。

- 判定箇所は `/auth/callback`・`updateSession()`（`proxy-session.ts`）・`getCurrentUser()`（`auth-user.ts`）の3つ。
  取り消しをログイン済みのセッションにも効かせるため、callback だけでなくリクエストごとに判定する（結果は `ttlSeconds`＝30秒キャッシュ）
- 取得失敗時は直前の判定を `maxStaleSeconds`（5分）まで使い、超えたら拒否。一度も判定できていない利用者・トークン未取得は拒否（許可を広げない）
- アプリ別トークンは StatusHub 管理画面「トークン発行」が issue-deck の共有トークン `CLIP_HIVE_ACCESS_APP_TOKEN` へ自動で書く。
  アプリは `SHARED_TOKEN_API_SECRET`・`ISSUE_DECK_URL` で読むだけで、トークン自体は1Password・GitHub Secrets・デプロイを経由しない
- `instrumentation.ts` が4分ごとにハートビートを送り、管理画面の「反映済み」の根拠にする
- Supabase が検証した `sub`・メール・確認済みかだけを送る。ブラウザの申告やユーザーメタデータは信じない
