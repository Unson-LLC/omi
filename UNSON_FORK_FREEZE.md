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

- `Repo Checks / Hygiene`（`.github/checks-manifest.yaml` の `omi-frozen-mobile-scope-gate`）が全 PR で変更範囲を自動判定する。許可されるのは `app/` 配下と凍結ゲート自身の固定 4 ファイル（本書、manifest、判定スクリプト、そのテスト）のみ。
- `backend/` 等バックエンド関連を含む変更、非モバイル変更、判定不能な変更（変更ファイル 0 件、不正パス、git 失敗など）は fail-closed で不合格とする。
- `runner-merge-policy.v1.json` の必須チェックは、停止中の `Backend Hermetic Merge Gate` から `Hygiene` + `Mobile Release Eligibility` への置換を案とする。
- 導入順: (1) policy 変更を先にメンテナー反映 → (2) 初回 CI 変更 PR を線 2 で合流 → 完了まで他 PR への合流承認は保留する。
