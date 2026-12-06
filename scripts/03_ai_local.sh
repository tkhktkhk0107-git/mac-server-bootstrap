#!/usr/bin/env bash
# 03_ai_local.sh — Apple Silicon 로컬 AI 스택(oMLX + OpenCode + Hermes)
#
# 하는 일
#   1. 이 Mac 의 통합 메모리(16/24/32/48/64/96/128GB)를 읽어 권장 모델·설정을 출력
#   2. oMLX 설치(Homebrew tap) + 모델 디렉터리 준비
#   3. OpenCode 설치(에이전트 실행기)
#   4. Hermes Agent 설치(선택)
#   5. launchd 템플릿으로 oMLX 상시 기동 등록(선택)
#
# 사용:
#   bash scripts/03_ai_local.sh [--dry-run] [--skip-hermes] [--with-launchd]
#
# 주의: 모델 파일은 여기서 받지 않는다(수십 GB). 관리 화면이나 huggingface-cli 로 받는다.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

WITH_LAUNCHD=0
SKIP_HERMES=0
for arg in "$@"; do
  case "$arg" in
    --dry-run)      DRY_RUN=1 ;;
    --yes|-y)       ASSUME_YES=1 ;;
    --with-launchd) WITH_LAUNCHD=1 ;;
    --skip-hermes)  SKIP_HERMES=1 ;;
    -h|--help)      sed -n '2,20p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "알 수 없는 옵션: $arg" ;;
  esac
done

assert_macos

MODEL_DIR="${OMLX_MODEL_DIR:-$HOME/Models}"
LOG_DIR="$HOME/Library/Logs"

# 1) 하드웨어 파악 ------------------------------------------------------------
step "1/6  하드웨어 확인"
CHIP="$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo 'Apple Silicon')"
MEM_BYTES="$(sysctl -n hw.memsize 2>/dev/null || echo 0)"
MEM_GB=$(( MEM_BYTES / 1024 / 1024 / 1024 ))
ok "칩: ${CHIP}"
ok "통합 메모리: ${MEM_GB}GB"
SW_VERS="$(sw_vers -productVersion 2>/dev/null || echo '?')"
info "macOS ${SW_VERS} (oMLX 는 macOS 15+ 권장)"

# 모델 서버가 실제로 쓸 수 있는 상한은 통합 메모리의 약 70~75%.
# macOS·앱·Docker 가 먼저 가져가기 때문에 100% 를 모델에 줄 수 없다.
CEILING_GB=$(( MEM_GB * 72 / 100 ))

step "1/6  ${MEM_GB}GB 기준 권장 구성"
if   (( MEM_GB <= 18 )); then TIER="16GB"
elif (( MEM_GB <= 26 )); then TIER="24GB"
elif (( MEM_GB <= 40 )); then TIER="32GB"
elif (( MEM_GB <= 56 )); then TIER="48GB"
elif (( MEM_GB <= 72 )); then TIER="64GB"
elif (( MEM_GB <= 110 )); then TIER="96GB"
else                          TIER="128GB+"
fi
ok "티어: ${TIER}  ·  모델에 줄 수 있는 상한(추정): 약 ${CEILING_GB}GB"

case "$TIER" in
  16GB)
    info "상주 가능: 4B~8B 4bit 1개 (예: Qwen3.x-8B-Instruct-4bit, GLM-4-9B 계열)"
    info "동시 상주: 불가. 임베딩 모델도 같은 프로세스에 넣지 말 것."
    info "권장: --memory-guard safe, 컨텍스트 16K~32K, 에이전트는 '작은 심부름'만."
    warn "27B/35B급은 올리지 마세요. 스왑으로 수 tok/s 까지 떨어집니다."
    ;;
  24GB)
    info "상주 가능: 12B~14B 4bit 1개 (예: 14B-Instruct-4bit)"
    info "권장: --memory-guard balanced, 컨텍스트 32K."
    ;;
  32GB)
    info "상주 가능: 27B 4bit 또는 14B 8bit 중 1개"
    info "권장: --memory-guard balanced, 컨텍스트 32K. 임베딩은 별도 소형 모델을 짧게."
    ;;
  48GB)
    info "상주 가능: 27B dense 4bit(약 15~17GB) 또는 35B-A3B MoE 4bit(가중치 약 19~20GB)"
    info "권장: 대형 모델 1개 + 임베딩/VLM-4B 동시 상주. 컨텍스트 32K~64K."
    info "실측 감각: 35B-A3B 4bit 는 MoE 라 생성이 빠르고(수십 tok/s), 27B dense 는 느리지만 일관적."
    warn "27B 와 35B 를 동시에 올리면 Metal 상한을 넘어 로드가 실패합니다(한 번에 하나)."
    ;;
  64GB)
    info "상주 가능: 35B-A3B 4bit + 임베딩/VLM 동시, 또는 32B 8bit 1개"
    info "권장: 컨텍스트 64K~128K. 에이전트 파일 탐색까지 실사용 가능."
    ;;
  96GB)
    info "상주 가능: 70B 4bit 또는 122B-A10B 4bit, 35B-A3B + 임베딩 + OCR 동시"
    info "권장: 컨텍스트 128K. 배치 작업·문서 파싱을 이 기계로 몰아넣기 좋음."
    ;;
  128GB+)
    info "상주 가능: 70B 8bit 또는 100B+ 4bit 계열, 여러 모델 동시 상주"
    info "권장: 중앙 '두뇌' 역할. 실행기는 다른 노드에 두는 편이 안전."
    ;;
esac
info "모델 상한은 oMLX 의 --memory-guard-gb 로 명시할 수 있습니다: --memory-guard-gb ${CEILING_GB}"

# 2) oMLX --------------------------------------------------------------------
step "2/6  oMLX (MLX 추론 서버)"
if have omlx; then
  ok "이미 설치됨: $(command -v omlx)  $(omlx --version 2>/dev/null | head -1 || true)"
elif [[ -d "/Applications/oMLX.app" ]]; then
  skip "oMLX.app 이 설치되어 있습니다(메뉴바 앱). CLI 는 ~/.omlx/bin/omlx 에 있습니다."
else
  if brew_bin >/dev/null; then
    info "Homebrew tap 등록 후 설치합니다."
    run "$(brew_bin)" tap jundot/omlx https://github.com/jundot/omlx || warn "tap 등록 실패"
    if [[ "${OMLX_WITH_KERNELS:-0}" == "1" ]]; then
      info "네이티브 커스텀 커널 포함 빌드(전체 Xcode + Metal 툴체인 필요)"
      run "$(brew_bin)" install jundot/omlx/omlx --with-custom-kernel || warn "커널 빌드 실패 — 커널 없이 재시도하세요"
    else
      run "$(brew_bin)" install jundot/omlx/omlx || warn "oMLX 설치 실패"
    fi
    info "커널이 필요하면(일부 모델 패밀리는 커널 없이 매우 느림): OMLX_WITH_KERNELS=1 로 재실행"
  else
    warn "Homebrew 가 없습니다. 먼저 scripts/01_base.sh 를 실행하거나 omlx.ai 에서 DMG 를 받으세요."
  fi
fi

info "모델 디렉터리: ${MODEL_DIR}"
run mkdir -p "$MODEL_DIR"
print_install_note \
  "모델은 관리 화면(http://127.0.0.1:8000/admin)에서 받거나, MLX 형식 디렉터리를 ${MODEL_DIR}/ 에 넣으세요." \
  "수동 기동: omlx serve --model-dir ${MODEL_DIR} --memory-guard-gb ${CEILING_GB}" \
  "brew services 로 관리하려면: brew services start omlx (기본값 ~/.omlx/models, 8000 포트)" \
  "설정은 ~/.omlx/settings.json 에 저장됩니다. CLI 플래그가 항상 우선합니다."

# 3) OpenCode ----------------------------------------------------------------
step "3/6  OpenCode (터미널 코딩 에이전트)"
if have opencode; then
  ok "이미 설치됨: $(opencode --version 2>/dev/null || echo '버전 확인 실패')"
else
  info "v1(stable) 라인을 설치합니다. tap 은 sst/tap -> anomalyco/tap 으로 옮겨졌습니다."
  if brew_bin >/dev/null && run "$(brew_bin)" install anomalyco/tap/opencode; then
    ok "설치 완료"
  else
    warn "Homebrew 설치 실패 — 공식 스크립트로 시도합니다."
    run_shell 'curl -fsSL https://opencode.ai/install | bash' || warn "OpenCode 설치 실패"
  fi
  info "v2 를 쓰려면: brew install anomalyco/tap/opencode-v2  (별도 명령·별도 설정)"
fi
info "로컬 모델 연결 예시는 templates/opencode.local.json.example 을 참고하세요."
info "OpenCode 는 프로젝트 루트의 AGENTS.md 를 읽습니다. templates/AGENTS.md.example 를 복사해 쓰세요."

# 4) Hermes ------------------------------------------------------------------
step "4/6  Hermes Agent (선택)"
if [[ "$SKIP_HERMES" == "1" ]]; then
  skip "--skip-hermes 지정됨"
elif have hermes; then
  ok "이미 설치됨: $(command -v hermes)"
else
  info "공식 설치 스크립트를 사용합니다(소스를 받아 uv 로 의존성 구성)."
  info "설치 스크립트: https://hermes-agent.nousresearch.com/install.sh"
  if ask "Hermes Agent 를 지금 설치할까요?" y; then
    run_shell 'curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash -s -- --non-interactive' \
      || warn "Hermes 설치 실패 — 위 URL 로그를 확인하세요."
    info "설치 후: source ~/.zshrc && hermes model   (모델/제공자 선택)"
    info "로컬 모델을 쓰려면 oMLX 의 http://127.0.0.1:8000/v1 을 OpenAI 호환 엔드포인트로 지정합니다."
  else
    skip "Hermes 설치 건너뜀"
  fi
fi

# 5) launchd 상시 기동(선택) --------------------------------------------------
step "5/6  oMLX 상시 기동 (launchd)"
if [[ "$WITH_LAUNCHD" != "1" ]]; then
  skip "기본은 건너뜁니다. 필요하면 --with-launchd 로 재실행하세요."
  info "brew services start omlx 로도 재부팅 후 자동 기동이 됩니다(대부분 이쪽이 간단)."
else
  OMLX_BIN="$(command -v omlx || echo "$HOME/.omlx/bin/omlx")"
  if [[ ! -x "$OMLX_BIN" && "$DRY_RUN" != "1" ]]; then
    warn "omlx 실행 파일을 찾지 못했습니다: $OMLX_BIN"
  fi
  run mkdir -p "$LOG_DIR" "$HOME/Library/LaunchAgents"
  render_template "$REPO_DIR/templates/com.local.omlx.plist.template" \
    "$HOME/Library/LaunchAgents/com.local.omlx.plist" \
    "__HOME__=$HOME" \
    "__OMLX_BIN__=$OMLX_BIN" \
    "__MODEL_DIR__=$MODEL_DIR" \
    "__LOG_DIR__=$LOG_DIR" \
    "__MEMORY_GUARD_GB__=$CEILING_GB"
  launchd_install "$HOME/Library/LaunchAgents/com.local.omlx.plist" "com.local.omlx"
  info "로그: $LOG_DIR/omlx.out.log"
fi

# 6) 요약 --------------------------------------------------------------------
step "6/6  다음 단계"
todo "모델 받기: http://127.0.0.1:8000/admin (oMLX 관리 화면)"
todo "연결 확인: curl -s http://127.0.0.1:8000/v1/models | head"
todo "프로젝트에 AGENTS.md 두기: cp $(basename "$REPO_DIR")/templates/AGENTS.md.example <프로젝트>/AGENTS.md"
todo "코딩 CLI 는 다음 스크립트: bash scripts/03_ai_coding_clis.sh"
todo "무료 API 순회가 필요하면: bash scripts/03_ai_free_router.sh"
ok "로컬 AI 스택 단계 끝"
