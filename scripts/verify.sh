#!/usr/bin/env bash
# verify.sh — 재부팅 전 "원격에서 다시 들어올 수 있는가" 자가진단
#
# 검사: FileVault / pmset / SSH / Tailscale / 필수 도구 / AI CLI / 로컬 모델 서버 /
#       선택 단계(llm-free 라우터) — 미설치·미기동은 [SKIP (optional)] 로 표시한다.
#
# 사용:
#   bash scripts/verify.sh            # 사람이 읽는 리포트
#   bash scripts/verify.sh --strict   # FAIL 이 있으면 종료코드 2
#
# 이 스크립트는 아무것도 바꾸지 않는다(읽기 전용).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
set +e   # 검사는 실패해도 계속 진행한다

STRICT=0
for arg in "$@"; do
  case "$arg" in
    --strict) STRICT=1 ;;
    -h|--help) sed -n '2,14p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "알 수 없는 옵션: $arg" ;;
  esac
done

N_OK=0; N_WARN=0; N_FAIL=0; N_SKIP=0
check_ok()   { ok   "$*"; N_OK=$((N_OK+1)); }
check_warn() { warn "$*"; N_WARN=$((N_WARN+1)); }
check_fail() { fail "$*"; N_FAIL=$((N_FAIL+1)); }
check_skip() { skip "$*   [SKIP (optional)]"; N_SKIP=$((N_SKIP+1)); }

section() { printf '\n%s── %s %s\n' "$C_HEAD" "$*" "$C_RESET"; }

printf '%s\n' "=============================================================="
printf ' mac-server-bootstrap :: verify  (%s)\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
printf ' host=%s  user=%s  macOS=%s  arch=%s\n' \
  "$(hostname)" "$(whoami)" "$(sw_vers -productVersion 2>/dev/null || echo '?')" "$(uname -m)"
printf '%s\n' "=============================================================="

# ---------------------------------------------------------------- 하드웨어 ---
section "하드웨어"
MEM_GB=$(( $(sysctl -n hw.memsize 2>/dev/null || echo 0) / 1024 / 1024 / 1024 ))
check_ok "칩: $(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo '?')"
check_ok "통합 메모리: ${MEM_GB}GB  (모델 상한 추정 $(( MEM_GB * 72 / 100 ))GB)"
if [[ "$(uname -m)" != "arm64" ]]; then
  check_warn "arm64 아님 — 로컬 MLX 스택 사용 불가"
fi
DISK_FREE="$(df -h / | awk 'NR==2 {print $4}')"
check_ok "루트 볼륨 여유: ${DISK_FREE}  (모델 캐시는 수십 GB)"
info "가동 시간: $(uptime | sed 's/^ *//')"

# ------------------------------------------------------------- 원격 생존 ---
section "원격 생존 (가장 중요)"
FV="$(fdesetup status 2>/dev/null || echo '확인 실패')"
case "$FV" in
  *"FileVault is On"*)
    check_warn "FileVault 켜짐 — 재부팅 시 디스크 암호를 콘솔에서 풀기 전까지 SSH/Tailscale 이 뜨지 않음"
    info "계획된 재부팅은 'sudo fdesetup authrestart' 사용(1회성 자동 해제)"
    ;;
  *"FileVault is Off"*) check_ok "FileVault 꺼짐 — 재부팅 후 원격 접속 즉시 가능" ;;
  *) check_warn "FileVault 상태 불명: ${FV}" ;;
esac

check_pmset() {
  local key="$1" want="$2" got
  got="$(pmset -g custom 2>/dev/null | awk -v k="$key" '$1==k {print $2}' | sort -u | paste -sd, -)"
  if [[ -z "$got" ]]; then
    check_warn "pmset ${key}: 값 없음(모델 미지원 가능)"
  elif [[ ",$got," == *",$want,"* ]]; then
    check_ok "pmset ${key}=${got}"
  else
    check_warn "pmset ${key}=${got} (기대 ${want})"
  fi
}
check_pmset sleep 0
check_pmset autorestart 1
check_pmset womp 1
check_pmset powernap 0

SSH_STATE="$(sudo -n systemsetup -getremotelogin 2>/dev/null || echo '확인 불가(암호 필요)')"
case "$SSH_STATE" in
  *": On"*) check_ok "원격 로그인(SSH) 켜짐" ;;
  *": Off"*) check_fail "원격 로그인(SSH) 꺼짐 — 시스템 설정 > 일반 > 공유 > 원격 로그인" ;;
  *) check_warn "SSH 상태: ${SSH_STATE}  (확인: sudo systemsetup -getremotelogin)" ;;
esac
if lsof -nP -iTCP:22 -sTCP:LISTEN >/dev/null 2>&1; then
  check_ok "22번 포트 LISTEN"
else
  check_warn "22번 포트 LISTEN 프로세스 없음"
fi

if have tailscale; then
  TS_STATE="$(tailscale status 2>&1 | head -1)"
  if [[ "$TS_STATE" == *"Logged out"* || "$TS_STATE" == *"not running"* || -z "$TS_STATE" ]]; then
    check_warn "Tailscale 상태 확인 필요: ${TS_STATE:-출력 없음}"
  else
    check_ok "Tailscale: ${TS_STATE}"
  fi
else
  check_warn "tailscale CLI 없음(Tailscale 미설치 또는 PATH 문제)"
fi

# ---------------------------------------------------------------- 필수 도구 ---
section "기본 도구"
for c in brew git tmux jq rg uv; do
  if have "$c"; then check_ok "$c: $(command -v "$c")"; else check_warn "$c 없음"; fi
done
GIT_NAME="$(git config --global user.name 2>/dev/null)"
GIT_MAIL="$(git config --global user.email 2>/dev/null)"
if [[ -n "$GIT_NAME" && -n "$GIT_MAIL" ]]; then
  check_ok "git identity: ${GIT_NAME} <${GIT_MAIL}>"
else
  check_warn "git user.name/user.email 미설정 — 커밋 불가"
fi
case ":$PATH:" in
  *":$HOME/.local/bin:"*) check_ok "PATH 에 ~/.local/bin 포함" ;;
  *) check_warn "PATH 에 ~/.local/bin 없음(uv tool 로 설치한 CLI 가 안 보일 수 있음)" ;;
esac

# ------------------------------------------------------------------ AI CLI ---
section "AI CLI"
for c in claude codex opencode hermes; do
  if have "$c"; then
    check_ok "$c: $(command -v "$c")  $("$c" --version 2>/dev/null | head -1)"
  else
    check_skip "$c 미설치"
  fi
done

if have codex; then
  if codex login status >/dev/null 2>&1; then
    check_ok "codex 로그인됨: $(codex login status 2>&1 | head -1)"
  else
    check_skip "codex 미로그인(codex login)"
  fi
fi

# ------------------------------------------------------------ 로컬 모델 서버 ---
section "로컬 모델 서버 (oMLX :8000)"
if have omlx || [[ -d /Applications/oMLX.app ]]; then
  check_ok "oMLX 설치됨"
else
  check_skip "oMLX 미설치"
fi
OMLX_JSON="$(curl -fsS --max-time 3 http://127.0.0.1:8000/v1/models 2>/dev/null)"
if [[ -n "$OMLX_JSON" ]]; then
  MODEL_COUNT="$(printf '%s' "$OMLX_JSON" | grep -o '"id"' | wc -l | tr -d ' ')"
  check_ok "oMLX 응답함 — 노출 모델 ${MODEL_COUNT}개"
else
  check_skip "oMLX 8000 포트 미응답(기동 전이면 정상)"
fi
if [[ -f "$HOME/Library/LaunchAgents/com.local.omlx.plist" ]]; then
  check_ok "launchd: com.local.omlx 등록 파일 있음"
else
  check_skip "launchd com.local.omlx 없음(brew services 사용 가능)"
fi
for p in "$HOME/Models" "${OMLX_MODEL_DIR:-}"; do
  [[ -n "$p" && -d "$p" ]] || continue
  n=$(find "$p" -maxdepth 2 -name "config.json" 2>/dev/null | wc -l | tr -d ' ')
  check_ok "모델 디렉터리 $p (모델 ${n}개 추정)"
done

# --------------------------------------------------------- 무료 LLM 라우터 ---
section "무료 LLM 라우터 (선택, :4000 litellm)"
ROUTER_DIR="${LLM_FREE_DIR:-$HOME/ai/litellm}"
if have litellm || uv tool list 2>/dev/null | grep -q '^litellm'; then
  check_ok "litellm 설치됨"
else
  check_skip "litellm 미설치 (scripts/03_ai_free_router.sh)"
fi
if [[ -f "$ROUTER_DIR/config.yaml" ]]; then
  check_ok "설정 파일: $ROUTER_DIR/config.yaml"
else
  check_skip "라우터 설정 없음"
fi
if [[ -f "$ROUTER_DIR/env.free-llm" ]]; then
  PERM="$(stat -f '%Lp' "$ROUTER_DIR/env.free-llm" 2>/dev/null || echo '?')"
  if [[ "$PERM" == "600" ]]; then
    check_ok "키 파일 권한 600"
  else
    check_warn "키 파일 권한 ${PERM} — chmod 600 권장"
  fi
  if grep -q 'REPLACE_ME' "$ROUTER_DIR/env.free-llm" 2>/dev/null; then
    check_warn "키 파일에 REPLACE_ME 가 남아 있습니다(사용할 제공자만 채우세요)"
  fi
else
  check_skip "키 파일 없음"
fi
if curl -fsS --max-time 3 "http://127.0.0.1:${LLM_FREE_PORT:-4000}/health/liveliness" >/dev/null 2>&1; then
  check_ok "라우터 응답: http://127.0.0.1:${LLM_FREE_PORT:-4000}"
else
  check_skip "라우터 4000 포트 미응답(선택 단계, 미사용이면 정상)"
fi
if [[ -f "$HOME/Library/LaunchAgents/com.local.litellm-free.plist" ]]; then
  check_ok "launchd: com.local.litellm-free 등록 파일 있음"
fi

# ------------------------------------------------------------------- 요약 ---
section "요약"
printf '  OK %-3s   WARN %-3s   FAIL %-3s   SKIP(optional) %-3s\n' "$N_OK" "$N_WARN" "$N_FAIL" "$N_SKIP"
if [[ "$N_FAIL" -gt 0 ]]; then
  printf '\n%s재부팅 전에 FAIL 항목을 먼저 해결하세요.%s\n' "$C_ERR" "$C_RESET"
elif [[ "$N_WARN" -gt 0 ]]; then
  printf '\n%s치명적이진 않지만 WARN 을 확인하세요(특히 FileVault).%s\n' "$C_WARN" "$C_RESET"
else
  printf '\n%s원격 생존 조건 충족 — 재부팅해도 원격에서 들어올 수 있습니다.%s\n' "$C_OK" "$C_RESET"
fi
printf '  재부팅: sudo shutdown -r now   (FileVault 켜짐이면 콘솔에서 암호 필요)\n'
printf '  안전한 재부팅: sudo fdesetup authrestart\n'

if [[ "$STRICT" == "1" && "$N_FAIL" -gt 0 ]]; then exit 2; fi
exit 0
