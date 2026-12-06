# 🍎 mac-server-bootstrap

Mac mini / Mac Studio 를 **"원격에서 굴러가는 AI 에이전트 서버"** 로 만드는 초기 셋업.
사람이 손으로 하던 5단계를 **멱등 스크립트**로 옮기고, 재부팅 후에도 원격에서 들어올 수 있는지를
`verify.sh` 로 먼저 확인한다.

- 대상: Apple Silicon(macOS 15+ 권장), 16GB ~ 128GB 통합 메모리
- 방식: Homebrew · launchd · pmset · Tailscale 위에 최소한으로 얹는다
- 겉치레 없음: 화려한 대시보드 대신 **재부팅해도 살아 있는가**를 먼저 본다

> 이 저장소에는 개인 계정·키·실제 호스트명이 없다. 모든 예시는 `<USER>`, `100.x.y.z`, `~/Projects/...` 같은 플레이스홀더다.

---

## 빠른 시작

```bash
git clone https://github.com/tkhktkhk0107-git/mac-server-bootstrap.git ~/Projects/mac-server-bootstrap
cd ~/Projects/mac-server-bootstrap

bash scripts/01_base.sh            # Homebrew, CLT, tmux, uv, Tailscale
bash scripts/02_power_server.sh    # 잠자기 금지, FileVault·SSH 점검   (관리자 암호)
bash scripts/03_ai_local.sh        # oMLX + OpenCode + (선택)Hermes
bash scripts/03_ai_coding_clis.sh  # Claude Code + Codex CLI
bash scripts/verify.sh             # 재부팅 전 자가진단
```

모든 스크립트는 `--dry-run` 을 받는다. 먼저 무엇을 할지 보고 실행하는 걸 권한다.

```bash
bash scripts/01_base.sh --dry-run
```

선택 단계(필요할 때만):

```bash
bash scripts/03_ai_free_router.sh --with-launchd   # 무료 tier LLM 순회 라우터(:4000)
bash scripts/04_health_monitor.sh --login-item    # 메뉴바 헬스 모니터(CPU·GPU·온도·LLM 상태)
bash scripts/03_ai_coding_clis.sh --plugins --project ~/Projects/my-app   # 플러그인 + AGENTS.md
```

---

## 왜 이 순서인가

서버가 "서버처럼" 동작하려면 네 가지가 **동시에** 성립해야 한다.

| 조건 | 깨지면 | 담당 |
|------|--------|------|
| 잠자기에 들지 않음 | 10분 뒤 SSH 가 끊긴다 | `pmset sleep 0` |
| 정전 후 자동 재시동 | 전원이 돌아와도 꺼져 있다 | `pmset autorestart 1` |
| SSH 가 켜져 있음 | 들어갈 길이 없다 | `systemsetup -setremotelogin on` |
| 디스크 암호가 부팅을 막지 않음 | 재부팅 후 원격에서 못 들어간다 | FileVault 정책 결정 |

마지막 항목이 가장 많이 놓친다. FileVault 는 보안상 옳지만, **켜 두면 원격 재부팅은 불가능**하다.
`02_power_server.sh` 와 `verify.sh` 는 이 사실을 숨기지 않고 경고한다.

---

## 스크립트

| 파일 | 역할 | 관리자 암호 | 멱등 |
|------|------|-------------|------|
| `scripts/01_base.sh` | Homebrew, Xcode CLT, git 설정 점검, tmux·jq·ripgrep·uv, Tailscale | 필요 | ✅ |
| `scripts/02_power_server.sh` | pmset 무중단 설정, FileVault 검사, 원격 로그인 | 필요 | ✅ |
| `scripts/03_ai_local.sh` | 메모리 티어 판정 → oMLX·OpenCode·Hermes 설치, launchd(선택) | 불필요 | ✅ |
| `scripts/03_ai_coding_clis.sh` | Claude Code + Codex CLI 병행 설치, 로그인 안내, 플러그인 4종(선택), AGENTS.md 배치 | 불필요 | ✅ |
| `scripts/03_ai_free_router.sh` | litellm 프록시로 무료 tier 순회(`llm-free`), **선택 단계** | 불필요 | ✅ |
| `scripts/04_health_monitor.sh` | 메뉴바 헬스 모니터 `Health.app` 빌드·설치·로그인 항목, **선택 단계** ([설명](apps/health-monitor/README.md)) | 불필요 | ✅ |
| `scripts/verify.sh` | 읽기 전용 진단 리포트 | 일부 항목 | ✅ |

공통 규칙

- `set -euo pipefail`, `bash -n` 통과
- 이미 설치된 것은 건너뛴다(재실행 안전)
- 실패는 조용히 넘기지 않고 `WARN`/`FAIL` 로 남긴다
- 시스템 파일을 임의로 편집하지 않는다(설정 파일은 새로 만들거나, 없을 때만 만든다)

---

## 메모리별 권장 구성

`03_ai_local.sh` 가 이 기기의 통합 메모리를 읽어 해당 줄을 출력한다.

| 통합 메모리 | 상주 가능 | 컨텍스트 | 현실적 용도 |
|-------------|-----------|----------|-------------|
| 16GB | 4B~8B 4bit 1개 | 16K~32K | 잔일·요약, 에이전트의 "손" |
| 24GB | 12B~14B 4bit | 32K | 문서 요약, 분류 |
| 32GB | 27B 4bit **또는** 14B 8bit | 32K | 코딩 보조(느림) |
| 48GB | 27B dense **또는** 35B-A3B(MoE) 4bit + 임베딩 | 32K~64K | 에이전트 실행기, 배치 |
| 64GB | 35B-A3B + 임베딩/VLM 동시 | 64K~128K | 파일 탐색까지 실사용 |
| 96GB | 70B 4bit 또는 122B-A10B 4bit | 128K | 문서 파싱·대규모 배치 |
| 128GB+ | 70B 8bit, 여러 모델 동시 | 128K | 중앙 "두뇌" |

핵심 상수: **모델에 줄 수 있는 메모리는 통합 메모리의 약 70~75%**. 나머지는 macOS·앱·Docker 가 쓴다.
`omlx serve --memory-guard-gb <값>` 로 상한을 명시하면 시스템이 죽는 대신 로드가 거부된다(거부가 낫다).

---

## 4계층 역할 분리 — 무엇을 어디에 연결하나

같은 "LLM"이라도 계층마다 요구가 다르다. 무료 라우터를 **모든 곳에** 물리면 코딩 세션이 중간에 깨진다.

```
 L1  판단·설계      사람 + 메인 어시스턴트            클라우드 모델
       │
 L2  로컬 추론      oMLX  27B / 35B-A3B 4bit          http://127.0.0.1:8000/v1
       │
 L3  코딩 CLI       Claude Code · Codex CLI          각자 구독/API 직접 연결
       │
 L4  잔일·배치      OpenCode · Hermes · 배치 워커     llm-free  (:4000)
                    └ Gemini · Groq · Cerebras · OpenRouter · Mistral (무료 tier 순회)
                       └ (선택) 최종 폴백: 로컬 oMLX
```

| 계층 | 담당 | 연결 | 이유 |
|------|------|------|------|
| **L1 판단·설계** | 사람 + 메인 어시스턴트 | 클라우드 | 맥락·기억·판단이 필요한 곳. 여기서만 비용을 쓴다 |
| **L2 로컬 추론** | oMLX (27B/35B-A3B) | `127.0.0.1:8000/v1` | 데이터가 밖으로 나가지 않고 한도가 없다 |
| **L3 코딩 CLI** | Claude Code, Codex CLI | 각자 구독/API **직접** | 도구 호출·긴 세션 안정성이 필수 |
| **L4 잔일·배치** | OpenCode, Hermes, 야간 배치 | `llm-free` (`:4000`) | 싸고, 실패해도 손실이 작다 |

> **`llm-free` 는 L4 전용이다.** Claude Code·Codex CLI 의 모델로 물리지 않는다.
> ① 에이전트 루프는 무료 한도를 분 단위로 소진하고,
> ② 제공자마다 도구 호출 형식이 조금씩 달라 세션이 중간에 깨지고,
> ③ 429 폴백으로 모델이 바뀌면 같은 작업의 일관성이 사라진다.
> 코딩은 L3 에 그대로 두고, **그 산출물을 요약·분류·번역하는 잔일만** L4 로 보낸다.

무료 tier 의 대가는 대개 데이터다. 비밀·개인정보·고객 데이터를 넣지 않는다.
자세히: [docs/FREE_LLM_ROUTER.md](docs/FREE_LLM_ROUTER.md)

### 무료 tier 가 전부 죽으면? — 로컬로 최종 폴백

429 가 몰려 배치가 멈추는 것을 막으려면, 마지막 후보를 로컬 oMLX 로 둔다.
`templates/litellm_free_router.yaml` 의 `llm-free-final` 주석을 해제하고 `fallbacks` 에 한 줄을 더한다.

```yaml
  - model_name: llm-free-final
    litellm_params:
      model: openai/<LOCAL_MODEL_ID>
      api_base: http://127.0.0.1:8080/v1     # 실제 omlx serve --port 값 (기본은 8000)
      api_key: sk-local-placeholder
      timeout: 600
```

기본값을 외우지 말고 확인한다: `curl -s http://127.0.0.1:8000/v1/models`(또는 8080) 가 응답하는 포트가 맞는 포트다.

---

## 코딩 CLI 두 종을 함께 쓴다

| | Claude Code | OpenAI Codex CLI |
|---|---|---|
| 설치 | `curl -fsSL https://claude.ai/install.sh \| bash` (자동 업데이트) 또는 `brew install --cask claude-code` | `brew install --cask codex` 또는 `curl -fsSL https://chatgpt.com/codex/install.sh \| sh` |
| 지침 파일 | `CLAUDE.md` (+ `AGENTS.md`) | `AGENTS.md` |
| 로그인 | `claude` → 브라우저 / `claude setup-token`(헤드리스) | `codex login` / `codex login --device-auth`(헤드리스) / `codex login --with-api-key` |
| 확인 | `claude --version`, `claude doctor` | `codex --version`, `codex doctor`, `codex login status` |

지침을 한 곳에서 관리하려면:

```bash
cd ~/Projects/my-app
cp <repo>/templates/AGENTS.md.example AGENTS.md
cp <repo>/templates/CLAUDE.md.example CLAUDE.md    # 안에 @AGENTS.md import 가 들어 있음
# 또는 하나만 두고 링크
ln -sf AGENTS.md CLAUDE.md
```

### 플러그인 4종 (선택, `--plugins`)

| 플러그인 | 무엇을 더하나 | 주의 |
|----------|----------------|------|
| `document-skills@anthropic-agent-skills` | PDF·DOCX·PPTX·XLSX 실제 생성/편집 | 소스 공개(source-available) 라이선스 — 재배포 금지 |
| `superpowers@claude-plugins-official` | TDD·디버깅·계획 방법론을 자동 발동 스킬로 | 프로젝트 규칙과 충돌하면 그것부터 조정 |
| `context7@context7-marketplace` | 라이브러리 최신 문서 조회(MCP) | 설치 후 `/mcp` 로 로그인 1회 |
| `ecc@ecc` | 에이전트·스킬 대량 묶음 | **훅 28개 실행**. 설치 전 `hooks/` 를 읽을 것 |

플러그인은 설정이 아니라 **실행되는 코드**다. 훅은 셸 명령을 돌린다.
처음엔 `project`/`local` 범위로 두고, 컨텍스트 비용은 `claude plugin details <name>` 의
`Always-on` 줄로 확인한다.

---

## 클라우드 연동: 동기화 폴더를 작업 공간으로 쓰지 않는다

서버에서는 OneDrive/Google Drive **동기화 앱 폴더**를 피하고 `rclone`·API·MCP 로 단방향 전송한다.
양방향 동기화는 오삭제 전파·충돌 사본·플레이스홀더 지연 때문에 자동화의 조용한 실패 원인이 된다.
자세히: [docs/CLOUD_SYNC.md](docs/CLOUD_SYNC.md)

```bash
rclone copy ~/Projects/report remote:reports/2026-12 --dry-run -v   # 먼저 dry-run
rclone copy ~/Projects/report remote:reports/2026-12 --progress
```

---

## 16GB → 48GB 이전

[docs/MIGRATION_CHECKLIST.md](docs/MIGRATION_CHECKLIST.md) 에 백업 항목(16개) → 복원 순서 →
Tailscale 노드 전환 → 48GB 검증(모델 상주·tok/s 측정) → 롤백 창 → 흔한 실패 6가지가 있다.

요약: **계정 이름을 같게**, **launchd plist 경로 재렌더링**, **옛 기기 2주 보관**.

---

## 템플릿

| 파일 | 용도 |
|------|------|
| `templates/AGENTS.md.example` | 로컬 에이전트가 파일 탐색에서 헤매지 않게 하는 짧은 길잡이(탐색 규칙 + 디렉터리 지도) |
| `templates/CLAUDE.md.example` | Claude Code 진입점. `@AGENTS.md` 로 공통 지침 import |
| `templates/tmux.conf` | 서버 운영용 tmux(마우스·10만 줄 스크롤백·vi 복사·상태바) |
| `templates/com.local.omlx.plist.template` | oMLX 를 `RunAtLoad` + `KeepAlive` 로 상시 기동, `--model-dir`·`--memory-guard-gb` 명시 |
| `templates/com.local.litellm-free.plist.template` | 무료 라우터 자동 기동(키는 plist 에 넣지 않고 래퍼가 읽음) |
| `templates/litellm_free_router.yaml` | `llm-free` 별칭 아래 무료 제공자 순회·폴백·쿨다운 |
| `templates/env.free-llm.example` | 제공자별 API 키 플레이스홀더(600, 커밋 금지) |
| `templates/run-litellm-free.sh.template` | 키 파일을 환경변수로 올린 뒤 litellm 을 exec |
| `templates/opencode.local.json.example` | OpenCode 에 oMLX·llm-free 프로바이더 등록 |

---

## 저장소 구조

```
mac-server-bootstrap/
├── README.md
├── LICENSE                      MIT
├── scripts/
│   ├── lib/common.sh            공용 헬퍼(run/render_template/launchd_install…)
│   ├── 01_base.sh
│   ├── 02_power_server.sh
│   ├── 03_ai_local.sh
│   ├── 03_ai_coding_clis.sh
│   ├── 03_ai_free_router.sh
│   ├── 04_health_monitor.sh
│   └── verify.sh
├── apps/
│   └── health-monitor/          메뉴바 헬스 모니터(SwiftUI 단일 파일)
├── docs/
│   ├── MIGRATION_CHECKLIST.md   16GB → 48GB
│   ├── CLOUD_SYNC.md            동기화 앱 vs rclone/API
│   ├── FREE_LLM_ROUTER.md       무료 tier 순회
│   └── TROUBLESHOOTING.md       실제 증상 15가지
└── templates/
    ├── AGENTS.md.example
    ├── CLAUDE.md.example
    ├── tmux.conf
    ├── com.local.omlx.plist.template
    ├── com.local.litellm-free.plist.template
    ├── litellm_free_router.yaml
    ├── env.free-llm.example
    ├── run-litellm-free.sh.template
    └── opencode.local.json.example
```

---

## 안전 수칙 (공개 저장소)

- 이 저장소에 **키·토큰·인증서·실제 호스트명·사설 IP·실명·이메일**을 넣지 않는다.
- 키는 `~/ai/litellm/env.free-llm` 처럼 저장소 **밖**에 두고 `chmod 600`.
- launchd plist 에 비밀을 넣지 않는다(평문이고 백업에 남는다). 래퍼 스크립트가 읽게 한다.
- `rclone sync`, `rm -rf`, `fdesetup disable` 은 **자동화에 넣지 않는다.** 넣을 때는 dry-run 로그부터.
- 무료 tier API 에는 비밀·개인정보를 보내지 않는다.

---

## 운영 루틴

```bash
# 매일 아침
bash scripts/verify.sh

# 재부팅 전
bash scripts/verify.sh --strict && sudo fdesetup authrestart

# 로컬 서버 상태
curl -s http://127.0.0.1:8000/v1/models | head
# 무료 라우터 상태
curl -s http://127.0.0.1:4000/health/liveliness

# 로그
tail -f ~/Library/Logs/omlx.out.log
tail -f ~/Library/Logs/litellm-free.err.log
```

문제가 생기면 [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md).

---

## 라이선스

MIT. 스크립트는 있는 그대로 제공되며, 실행 결과(설정 변경·데이터 손실)의 책임은 사용자에게 있다.
특히 `pmset`, `fdesetup`, `systemsetup`, `launchctl` 은 시스템 전역에 영향을 준다.
`--dry-run` 으로 먼저 확인하기를 권한다.
