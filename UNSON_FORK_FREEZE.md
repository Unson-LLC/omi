# Unson-LLC/omi Fork Freeze Notice (Option A — Phase 1)

- **Effective Date:** 2026-11-25
- **Decision Reference:** Item #78 (Operator-approved 2-phase closed-boundary Omi plan for Brainbase Medical Vertical)

## Policy

1. **Upstream tracking is frozen.** Do not merge `BasedHardware/omi:main` into this fork. Stale upstream merge PRs (#13, #16) are closed and non-mobile/scheduled upstream workflows (`guardrail-baseline-pulse.yml`, `desktop_*`, `backend-*`, `gcp_*`, `jit_qa_*`, etc.) are disabled.
2. **Closed-boundary rule for audio/transcripts & Phase 1 Firebase disclosure.** Audio and transcript payloads must go only to Unson / customer-controlled closed endpoints (`brainbase-omi` Take Cloudflare or Matsu on-prem). Never route audio or transcripts through `api.omi.me`, Plaud, or Firebase. As an explicit Phase 1 limitation of this frozen fork, personal Firebase (`firebase_options_personal.dart`) remains solely for iOS app login and is never sent audio or transcript data; Phase 2 removes Firebase completely.
3. **No secrets, tokens, or PHI in this repository.** Never commit API keys, secrets, bearer tokens, device credentials, or patient-identifiable health information (PHI) to this repository, PRs, or test fixtures.
4. **Phase 1 scope on this fork.** Only surgical stability fixes required for the owner's physical iPhone E2E pilot (PR #9 `HttpPoolManager`, PR #10 crash-safe `drain()` + container path recovery) are accepted on `main`.
5. **Build locality.** Never clone or build this Flutter/iOS repository on `unson-lightsail`. Dart checks run on Public GitHub Actions (`ubuntu-latest`); physical iOS signing and install run single-shot on Mac mini local only.
6. **Phase 2 sunset.** After Phase 1 physical E2E proves the closed boundary and `knowledge_event.v1` bridge, this fork will be archived once the lightweight Unson-owned BLE/WAL client (`sdks/device` protocol, zero Firebase, short-lived leased device auth) ships for Take and Matsu.

## モバイル限定差分の自動判定（Phase 1 凍結ゲート）

- 許可される PR は次のどちらか一方のみ（混在禁止）。
  - (a) `app/` 配下のみの変更
  - (b) 固定ゲートファイルのみの変更: `UNSON_FORK_FREEZE.md`、`.github/checks-manifest.yaml`、`.github/scripts/check_omi_frozen_scope.py`、`.github/scripts/test_check_omi_frozen_scope.py`、`.github/workflows/omi-frozen-mobile-scope-gate.yml`
- ゲートファイルと `app/`、またはゲートファイルとその他のパス（`backend/` 等）を同一 PR に混ぜると `gate-file-mixed-denied` で fail-closed とする。`backend/` 等バックエンド関連、非モバイル変更、判定不能な変更（変更ファイル 0 件、不正パス、git 失敗など）も不合格とする。
- 判定スクリプトに `--base <ref>` を渡し、かつ `<ref>`（`main`）が既に `.github/scripts/check_omi_frozen_scope.py` を持つ場合、`main` 側のコピーも同じ変更パスに対して実行し（出力は `[base-recheck]` 接頭辞）、どちらかが不合格なら不合格とする。`main` 側に存在しない初回導入 PR では `base-script-absent` を表示して head 側スクリプトのみで判定する。`<ref>` が不正な場合は fail-closed。
- 必須チェックは独立ワークフロー `.github/workflows/omi-frozen-mobile-scope-gate.yml`（job `Frozen Mobile Scope Gate`、`main` 宛ての `push` / `pull_request` のみで起動し `edited` / `labeled` / `unlabeled` では起動しない）を `runner-merge-policy.v1.json` の required check とする。`Repo Checks / Hygiene` は `repo-checks.yml` が `edited` / `labeled` / `unlabeled` でも動き、その際 `Hygiene` が `skipped` になって `runner-merge` が受理しないため使わない。
- **残余リスク**: GitHub Actions の `pull_request` ワークフローは PR のマージ ref 上のファイルを実行し、`pull_request_target` はチェックランを PR の `head_sha` ではなくベース SHA に付ける。そのため、PR が自分のブランチ上でワークフロー YAML・manifest・判定スクリプトを書き換えると、リポジトリ内 CI チェックを回避し得る（`--base` による `main` 側再評価は緩和策であり、ワークフロー YAML 自体の書き換えは防げない）。残る防壁は、線 2 のオーナー承認（`SATO_APPROVAL`）、独立した他ベンダーの `RUNNER_REVIEW` + `RUNNER_VERIFY`、および任意のコントロールプレーン強化としての `runner-merge` 側でのゲートファイル PR 拒否である。
- 導入順: (1) オーナー承認済みの workflow push（Plan B）で `.github/workflows/omi-frozen-mobile-scope-gate.yml` を追加し、あわせて本 PR（#22）を `main` に合流 → (2) メンテナーが `runner-merge-policy.v1.json` に `required_checks: ["Frozen Mobile Scope Gate", "Mobile Release Eligibility"]` を反映 → (3) 上記 2 点が揃うまで他 PR への合流承認は保留する。
