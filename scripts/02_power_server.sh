#!/usr/bin/env bash
# 02_power_server.sh — 재부팅·정전·잠자기에서 살아남는 "서버형" 전원 설정
#
# 하는 일
#   1. pmset: sleep 0, autorestart 1, womp 1, powernap 0  (+노트북이면 disablesleep)
#   2. FileVault 상태 검사 — 켜져 있으면 "재부팅 후 원격 접속 불가" 경고
#   3. 원격 로그인(SSH) 상태 점검/활성화
#   4. 적용 결과를 pmset -g custom 으로 재확인
#
# 사용:
#   bash scripts/02_power_server.sh [--dry-run]
#
# 관리자 암호가 필요하다(pmset, systemsetup).
# FileVault 는 끄지 않는다. 켜져 있으면 경고와 대안만 제시한다.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --yes|-y)  ASSUME_YES=1 ;;
    -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "알 수 없는 옵션: $arg" ;;
  esac
done

assert_macos
need_sudo "전원 설정(pmset)과 원격 로그인 변경"

# pmset -g custom 에서 key 의 값을 뽑는다(전원 소스별 값이 다르면 콤마로 연결).
pmset_value() {
  local key="$1"
  pmset -g custom 2>/dev/null \
    | awk -v k="$key" '$1==k {print $2}' \
    | sort -u | paste -sd, - 2>/dev/null || true
}

apply_pmset() {
  local key="$1" want="$2" why="$3"
  info "pmset -a ${key} ${want}   # ${why}"
  run sudo pmset -a "$key" "$want" || warn "pmset ${key} 설정 명령이 실패했습니다."
}

# 1) 잠자기·전원 -----------------------------------------------------------------
step "1/4  잠자기/전원 동작"
apply_pmset sleep       0 "시스템 잠자기 금지 — 원격 세션이 끊기지 않게"
apply_pmset powernap    0 "Power Nap 금지 — 깨어 있는 척 하지 말고 계속 깨어 있게"
apply_pmset womp        1 "Wake on LAN — 같은 네트워크에서 깨울 수 있게"
apply_pmset autorestart 1 "정전 복구 후 자동 재시동"

if pmset -g batt 2>/dev/null | grep -qi "InternalBattery"; then
  apply_pmset disablesleep 1 "노트북: 덮개를 닫아도 잠자기에 들지 않게(서버 용도)"
  info "노트북을 서버로 쓸 때는 전원 어댑터를 항상 연결하고, 발열·배터리 팽창을 주기적으로 확인하세요."
fi

# 디스플레이까지 꺼지지 않게 하려면(불필요한 전력 소모) KEEP_DISPLAY_AWAKE=1
if [[ "${KEEP_DISPLAY_AWAKE:-0}" == "1" ]]; then
  apply_pmset displaysleep 0 "디스플레이 항상 켜기(기본은 꺼짐 허용)"
else
  info "디스플레이는 꺼져도 됩니다(기본값 유지). 켜 두려면 KEEP_DISPLAY_AWAKE=1 로 재실행."
fi

step "1/4  적용 결과 확인"
PMSET_FAIL=0
for pair in "sleep:0" "autorestart:1" "womp:1" "powernap:0"; do
  key="${pair%%:*}"
  want="${pair##*:}"
  got="$(pmset_value "$key")"
  if [[ -z "$got" ]]; then
    warn "${key}: 값을 읽지 못했습니다(이 모델에서 미지원일 수 있음)"
    PMSET_FAIL=1
  elif [[ ",$got," == *",$want,"* ]]; then
    ok "${key}=${got}"
  else
    warn "${key}=${got} (기대값 ${want}) — 모델/OS 가 지원하지 않거나 다른 설정이 덮어썼습니다"
    PMSET_FAIL=1
  fi
done
if [[ "$PMSET_FAIL" == "1" ]]; then
  print_install_note \
    "Apple Silicon 일부 모델은 'autorestart'(정전 후 자동 재시동)를 CLI 로 받지 않습니다." \
    "그 경우 시스템 설정 > 에너지(또는 배터리) > '정전 후 자동으로 시동' 을 직접 켜세요." \
    "회사·학교 관리 Mac 은 MDM 프로파일이 pmset 을 되돌릴 수 있습니다."
fi

# 2) FileVault ---------------------------------------------------------------
step "2/4  FileVault (디스크 암호화)"
FV_STATUS="$(fdesetup status 2>/dev/null || echo '확인 실패')"
info "$FV_STATUS"
if [[ "$FV_STATUS" == *"FileVault is On"* ]]; then
  warn "FileVault 가 켜져 있습니다 — 재부팅하면 디스크 암호를 풀기 전까지 SSH·Tailscale 이 뜨지 않습니다."
  print_install_note \
    "즉 '재부팅하면 원격에서 못 들어간다'는 뜻입니다. 아래 중 하나를 고르세요." \
    "1) 그대로 둔다: 재부팅은 물리 접근이 가능할 때만. 계획된 재부팅은 'sudo fdesetup authrestart' 로 하면 1회성으로 암호를 미리 받아 자동 해제 후 재시동한다." \
    "2) 끈다(권장하지 않음): sudo fdesetup disable  — 분실 시 디스크 내용이 그대로 노출된다." \
    "3) 원격 재부팅 자동화가 꼭 필요하면 FileVault 대신 별도 보안 정책(파일 단위 암호화·물리 잠금)을 검토한다."
else
  ok "FileVault 꺼짐 — 재부팅 후 원격 접속이 바로 살아납니다."
fi

# 3) 원격 로그인(SSH) ---------------------------------------------------------
step "3/4  원격 로그인(SSH)"
SSH_STATE="$(sudo systemsetup -getremotelogin 2>/dev/null || echo '확인 실패')"
info "$SSH_STATE"
if [[ "$SSH_STATE" == *"On"* ]]; then
  ok "Remote Login 켜짐"
else
  info "켜기를 시도합니다(로컬 콘솔 세션에서만 성공합니다)."
  if run sudo systemsetup -setremotelogin on 2>/dev/null; then
    ok "Remote Login 켜짐"
  else
    warn "원격 세션에서는 켤 수 없습니다(보안상 macOS 가 막음)."
    info "시스템 설정 > 일반 > 공유 > '원격 로그인' 을 직접 켜세요."
    info "그 뒤 확인: ssh $(whoami)@localhost 'echo ok'"
  fi
fi
if have lsof; then
  if lsof -nP -iTCP:22 -sTCP:LISTEN >/dev/null 2>&1; then
    ok "22번 포트 LISTEN 확인"
  else
    warn "22번 포트에서 수신 중인 프로세스가 없습니다(SSH 꺼짐 가능)."
  fi
fi
info "보안: 가능하면 공유기 포트포워딩으로 22번을 열지 말고 Tailscale SSH 를 쓰세요."

# 4) 요약 --------------------------------------------------------------------
step "4/4  요약"
pmset -g custom 2>/dev/null | sed 's/^/    /' || true
print_install_note \
  "재부팅 전에 'bash scripts/verify.sh' 로 원격 생존 조건을 먼저 확인하세요." \
  "긴 작업 중 임시로 잠자기를 막으려면: caffeinate -dimsu <명령>" \
  "원격 재부팅: sudo shutdown -r now (FileVault 가 켜져 있으면 콘솔 접근 필요)"
