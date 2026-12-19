import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { isPublicPath } from "./public-paths.ts";

// デプロイのヘルスチェックはサブPC上で 127.0.0.1 から未ログインのまま叩く（#207・#240）。
test("/api/app-version は未ログインでも開ける", () => {
  assert.equal(isPublicPath("/api/app-version"), true);
});

test("他の API は公開しない", () => {
  for (const pathname of ["/api/videos", "/api/tags", "/api/storage", "/api/app-versionx", "/api"]) {
    assert.equal(isPublicPath(pathname), false, pathname);
  }
});

test("従来の公開パスは変わらない", () => {
  for (const pathname of ["/", "/auth/signin", "/auth/google", "/auth/callback", "/auth/signout"]) {
    assert.equal(isPublicPath(pathname), true, pathname);
  }
  assert.equal(isPublicPath("/videos"), false);
  assert.equal(isPublicPath("/auth/pin"), false);
});

test("/api/app-version はキャッシュさせず APP_COMMIT_SHA を返す", () => {
  const source = readFileSync(new URL("../../app/api/app-version/route.ts", import.meta.url), "utf8");

  assert.match(source, /export const dynamic = "force-dynamic"/);
  assert.match(source, /"Cache-Control": "no-store"/);
  assert.match(source, /sha: process\.env\.APP_COMMIT_SHA \|\| null/);
});

// 稼働中の版の照合が「HTTP 200 だけで成功」へ戻っていないことを確かめる（#207・#240）。
// 本番はサブPCの deploy/subpc/deploy.sh が配備し、/api/app-version の sha がタグの SHA に
// なるまで成功にしない。
test("deploy.sh は APP_COMMIT_SHA を書き、/api/app-version の sha と照合してから成功にする", () => {
  const script = readFileSync(new URL("../../../deploy/subpc/deploy.sh", import.meta.url), "utf8");

  assert.match(script, /printf 'APP_COMMIT_SHA=%s\\n' "\$sha" >"\$build_dir\/\.env\.production\.local"/);
  assert.match(script, /curl -fsS --max-time 5 "http:\/\/127\.0\.0\.1:\$port\/api\/app-version"/);
  assert.match(script, /\[\[ "\$running_sha" == "\$sha" \]\] \|\| fail/);
  // SHA を書いてから再起動し、照合が成功の記録より前にあること
  const shaWrite = script.indexOf("APP_COMMIT_SHA=%s");
  const restart = script.indexOf("systemctl --user restart clip-hive.service\n", shaWrite);
  const verify = script.indexOf('[[ "$running_sha" == "$sha" ]] || fail');
  const recordSuccess = script.indexOf('>"$STATE_DIR/deployed"');
  assert.ok(shaWrite > 0 && shaWrite < restart && restart < verify && verify < recordSuccess);
});

test("deploy.yml はVPSへ配備しない（配備はサブPCがタグを取りに行う。#240）", () => {
  const workflow = readFileSync(new URL("../../../.github/workflows/deploy.yml", import.meta.url), "utf8");

  assert.doesNotMatch(workflow, /ssh /);
  assert.match(workflow, /git push origin "\$TAG"/);
});
