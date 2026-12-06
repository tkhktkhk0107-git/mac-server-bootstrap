#!/usr/bin/env bash
# 03_ai_free_router.sh — 무료 LLM API 순회 라우터(llm-free) 세팅 [선택 단계]
#
# free tier 제공자 여러 곳을 하나의 OpenAI 호환 엔드포인트로 묶는다.
#   앱(OpenCode/Hermes/스크립트) → http://127.0.0.1:4000/v1 , 모델명 "llm-free"
#
# 하는 일
#   1. litellm[proxy] 를 uv tool 로 설치(멱등)
#   2. ~/ai/litellm/ 에 config.yaml · env.free-llm · run.sh 배치
#   3. (선택) launchd 로 로그인 시 자동 기동 등록
#   4. 헬스체크
#
# 사용:
#   bash scripts/03_ai_free_router.sh [--dry-run] [--with-launchd] [--config-only]
#
# 키는 절대 이 저장소에 넣지 않는다. ~/ai/litellm/env.free-llm (600) 에만 둔다.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

WITH_LAUNCHD=0
CONFIG_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --dry-run)      DRY_RUN=1 ;;
    --yes|-y)       ASSUME_YES=1 ;;
    --with-launchd) WITH_LAUNCHD=1 ;;
    --config-only)  CONFIG_ONLY=1 ;;
    -h|--help)      sed -n '2,20p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "알 수 없는 옵션: $arg" ;;
  esac
done

assert_macos

ROUTER_DIR="${LLM_FREE_DIR:-$HOME/ai/litellm}"
CONFIG_FILE="$ROUTER_DIR/config.yaml"
ENV_FILE="$ROUTER_DIR/env.free-llm"
RUN_SH="$ROUTER_DIR/run.sh"
LOG_DIR="$HOME/Library/Logs"
PORT="${LLM_FREE_PORT:-4000}"

step "1/5  사전 조건"
if have uv; then
  ok "uv: $(uv --version 2>/dev/null || echo '?')"
else
  warn "uv 가 없습니다. 먼저 scripts/01_base.sh 를 실행하세요(또는 brew install uv)."
fi
run mkdir -p "$ROUTER_DIR" "$LOG_DIR"
ok "라우터 홈: $ROUTER_DIR"

# 1) litellm[proxy] ----------------------------------------------------------
step "2/5  litellm[proxy] 설치"
if [[ "$CONFIG_ONLY" == "1" ]]; then
  skip "--config-only: 설치 생략"
elif have litellm; then
  ok "이미 설치됨: $(command -v litellm)"
elif have uv && uv tool list 2>/dev/null | grep -q '^litellm'; then
  ok "uv tool 에 이미 설치됨"
else
  info "uv tool install 'litellm[proxy]'  (전역 CLI 도구로 설치, 프로젝트 가상환경을 오염시키지 않음)"
  if run uv tool install 'litellm[proxy]'; then
    ok "설치 완료"
  else
    warn "uv tool 설치 실패 — 가상환경 방식으로 대체합니다."
    run uv venv "$ROUTER_DIR/.venv" || true
    run uv pip install --python "$ROUTER_DIR/.venv/bin/python" 'litellm[proxy]' || warn "litellm 설치 실패"
  fi
fi

LITELLM_BIN="$(command -v litellm || true)"
if [[ -z "$LITELLM_BIN" ]]; then
  if [[ -x "$ROUTER_DIR/.venv/bin/litellm" ]]; then
    LITELLM_BIN="$ROUTER_DIR/.venv/bin/litellm"
  elif [[ -x "$HOME/.local/bin/litellm" ]]; then
    LITELLM_BIN="$HOME/.local/bin/litellm"
  else
    LITELLM_BIN="$HOME/.local/bin/litellm"
    warn "litellm 실행 파일을 찾지 못했습니다(예상 위치: $LITELLM_BIN)"
  fi
fi
[[ "$DRY_RUN" != "1" ]] && [[ -x "$LITELLM_BIN" ]] && ok "litellm: $LITELLM_BIN"

# 2) 설정 파일 ---------------------------------------------------------------
step "3/5  설정 파일 배치"
if [[ -f "$CONFIG_FILE" ]]; then
  skip "기존 설정 유지: $CONFIG_FILE"
  info "템플릿과 비교하려면: diff -u templates/litellm_free_router.yaml $CONFIG_FILE"
else
  render_template "$REPO_DIR/templates/litellm_free_router.yaml" "$CONFIG_FILE"
fi

if [[ -f "$ENV_FILE" ]]; then
  skip "기존 키 파일 유지: $ENV_FILE  (권한 $(stat -f '%Lp' "$ENV_FILE" 2>/dev/null || echo '?'))"
else
  render_template "$REPO_DIR/templates/env.free-llm.example" "$ENV_FILE" \
    "__ROUTER_DIR__=$ROUTER_DIR"
  if [[ "$DRY_RUN" != "1" ]]; then
    chmod 0600 "$ENV_FILE"
    ok "키 파일 생성(600): $ENV_FILE"
  fi
  warn "아직 키가 비어 있습니다(REPLACE_ME). 아래에서 발급 후 채우세요:"
  print_install_note \
    "GEMINI_API_KEY      https://aistudio.google.com/apikey" \
    "GROQ_API_KEY        https://console.groq.com/keys" \
    "CEREBRAS_API_KEY    https://cloud.cerebras.ai/" \
    "OPENROUTER_API_KEY  https://openrouter.ai/keys  (:free 모델만 사용)" \
    "MISTRAL_API_KEY     https://console.mistral.ai/"
fi

render_template "$REPO_DIR/templates/run-litellm-free.sh.template" "$RUN_SH" \
  "__HOME__=$HOME" \
  "__ROUTER_DIR__=$ROUTER_DIR" \
  "__LITELLM_BIN__=$LITELLM_BIN" \
  "__PORT__=$PORT"
if [[ "$DRY_RUN" != "1" ]]; then chmod 0700 "$RUN_SH"; fi

# 3) 기동 ---------------------------------------------------------------------
step "4/5  기동"
if [[ "$DRY_RUN" != "1" ]] && curl -fsS --max-time 2 "http://127.0.0.1:${PORT}/health/liveliness" >/dev/null 2>&1; then
  ok "이미 ${PORT} 포트에서 응답 중입니다"
else
  if [[ "$WITH_LAUNCHD" == "1" ]]; then
    render_template "$REPO_DIR/templates/com.local.litellm-free.plist.template" \
      "$HOME/Library/LaunchAgents/com.local.litellm-free.plist" \
      "__HOME__=$HOME" \
      "__RUN_SH__=$RUN_SH" \
      "__LOG_DIR__=$LOG_DIR"
    launchd_install "$HOME/Library/LaunchAgents/com.local.litellm-free.plist" "com.local.litellm-free"
  else
    info "백그라운드로 띄웁니다(이 로그인 세션 안에서만 유지)."
    run_shell "nohup '$RUN_SH' >'$LOG_DIR/litellm-free.out.log' 2>&1 &" || warn "기동 실패"
    info "재부팅 후에도 유지하려면 --with-launchd 로 재실행하세요."
  fi
fi

# 4) 헬스체크 -----------------------------------------------------------------
step "5/5  헬스체크"
if [[ "$DRY_RUN" == "1" ]]; then
  skip "dry-run: 헬스체크 생략"
else
  for i in 1 2 3 4 5 6 7 8 9 10; do
    if curl -fsS --max-time 2 "http://127.0.0.1:${PORT}/health/liveliness" >/dev/null 2>&1; then
      ok "라우터 응답: http://127.0.0.1:${PORT}"
      break
    fi
    sleep 1
    if [[ "$i" == "10" ]]; then
      warn "응답 없음 — 로그를 확인하세요: $LOG_DIR/litellm-free.out.log"
      info "직접 실행해 원인 보기: $RUN_SH"
    fi
  done
fi

print_install_note \
  "연결: base_url=http://127.0.0.1:${PORT}/v1  , model=llm-free  (api_key 는 아무 문자열이나 가능)" \
  "확인: curl -s http://127.0.0.1:${PORT}/v1/models | head" \
  "테스트: curl -s http://127.0.0.1:${PORT}/v1/chat/completions -H 'Content-Type: application/json' -d '{\"model\":\"llm-free\",\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}]}'" \
  "무료 tier 는 분당/일당 한도가 있고, 입력이 제공자 쪽에 남을 수 있습니다. 비밀·개인정보를 넣지 마세요." \
  "상세: docs/FREE_LLM_ROUTER.md"
ok "무료 LLM 라우터 단계 끝"
