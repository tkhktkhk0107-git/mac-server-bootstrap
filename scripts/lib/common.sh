#!/usr/bin/env bash
# scripts/lib/common.sh
# 모든 스크립트가 source 해서 쓰는 공용 헬퍼. 직접 실행하지 않는다.
#
#   source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
#
# 제공하는 것
#   step/info/ok/warn/fail/skip/die  로그 출력
#   run / run_shell                  DRY_RUN 지원 실행 래퍼
#   have / ask / assert_macos        환경 확인
#   need_sudo                        관리자 권한 확보(암호 프롬프트 1회)
#   brew_install_formula / cask      멱등 설치
#   render_template / launchd_install  템플릿 렌더링·launchd 등록

if [[ -n "${MSB_COMMON_SOURCED:-}" ]]; then return 0; fi
MSB_COMMON_SOURCED=1

set -euo pipefail

DRY_RUN="${DRY_RUN:-0}"
ASSUME_YES="${ASSUME_YES:-0}"

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  C_RESET=$'\033[0m'
  C_DIM=$'\033[2m'
  C_OK=$'\033[32m'
  C_WARN=$'\033[33m'
  C_ERR=$'\033[31m'
  C_HEAD=$'\033[1;36m'
else
  C_RESET=""; C_DIM=""; C_OK=""; C_WARN=""; C_ERR=""; C_HEAD=""
fi

# ---------------------------------------------------------------- logging ---
step() { printf '\n%s==> %s%s\n' "$C_HEAD" "$*" "$C_RESET"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '%s  OK  %s %s\n' "$C_OK" "$C_RESET" "$*"; }
warn() { printf '%s WARN %s %s\n' "$C_WARN" "$C_RESET" "$*" >&2; }
fail() { printf '%s FAIL %s %s\n' "$C_ERR" "$C_RESET" "$*" >&2; }
skip() { printf '%s SKIP %s %s\n' "$C_DIM" "$C_RESET" "$*"; }
die()  { fail "$*"; exit 1; }
todo() { printf '%s  ->  %s %s\n' "$C_DIM" "$C_RESET" "$*"; }

# --------------------------------------------------------------- running ---
# run <cmd...>          : DRY_RUN 이면 출력만, 아니면 실행
# run_shell "<script>"  : 파이프가 섞인 한 줄 설치 스크립트용
run() {
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '%s [dry-run]%s %s\n' "$C_DIM" "$C_RESET" "$*"
    return 0
  fi
  "$@"
}

run_shell() {
  local script="$1"
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '%s [dry-run]%s %s\n' "$C_DIM" "$C_RESET" "$script"
    return 0
  fi
  bash -c "$script"
}

# ---------------------------------------------------------------- checks ---
have() { command -v "$1" >/dev/null 2>&1; }

# ask "질문" y|n   -> 0 이면 yes. ASSUME_YES=1 이거나 tty 가 없으면 기본값.
ask() {
  local q="$1" default="${2:-n}" ans=""
  if [[ "$ASSUME_YES" == "1" ]]; then [[ "$default" == "y" ]]; return; fi
  if [[ ! -t 0 ]]; then [[ "$default" == "y" ]]; return; fi
  read -r -p "$q [$default] " ans || true
  ans="${ans:-$default}"
  [[ "$ans" =~ ^[Yy] ]]
}

assert_macos() {
  [[ "$(uname -s)" == "Darwin" ]] || die "macOS 전용 스크립트입니다 (현재: $(uname -s))."
  if [[ "$(uname -m)" != "arm64" ]]; then
    warn "Apple Silicon(arm64)이 아닙니다. 로컬 AI 스택(oMLX/MLX)은 arm64 전용입니다."
  fi
}

# need_sudo "이유" — 암호를 한 번만 받아 캐시해 둔다.
need_sudo() {
  local why="${1:-관리자 권한이 필요합니다}"
  if [[ "$(id -u)" -eq 0 ]]; then return 0; fi
  if [[ "$DRY_RUN" == "1" ]]; then
    info "[dry-run] sudo 필요: $why"
    return 0
  fi
  info "관리자 암호 입력이 필요합니다 — $why"
  sudo -v || die "sudo 권한을 얻지 못했습니다."
}

# macOS 기본 sed 는 -i 에 확장자를 요구한다. GNU/BSD 양쪽에서 동작하는 형태로 쓴다.
sed_inplace() {
  local expr="$1" file="$2"
  sed -i.bak "$expr" "$file"
  rm -f "${file}.bak"
}

# --------------------------------------------------------------- Homebrew ---
BREW_BIN=""
brew_bin() {
  if [[ -z "$BREW_BIN" ]]; then
    if have brew; then
      BREW_BIN="$(command -v brew)"
    elif [[ -x /opt/homebrew/bin/brew ]]; then
      BREW_BIN=/opt/homebrew/bin/brew
    elif [[ -x /usr/local/bin/brew ]]; then
      BREW_BIN=/usr/local/bin/brew
    fi
  fi
  [[ -n "$BREW_BIN" ]] && printf '%s' "$BREW_BIN"
}

brew_install_formula() {
  local name="$1"
  if ! brew_bin >/dev/null; then
    warn "Homebrew 가 없어 '$name' 설치를 건너뜁니다."
    return 0
  fi
  if "$(brew_bin)" list --formula 2>/dev/null | grep -qx "$name"; then
    skip "brew formula 이미 설치됨: $name"
    return 0
  fi
  info "brew install $name"
  run "$(brew_bin)" install "$name" || warn "brew install $name 실패"
}

brew_install_cask() {
  local name="$1"
  if ! brew_bin >/dev/null; then
    warn "Homebrew 가 없어 cask '$name' 설치를 건너뜁니다."
    return 0
  fi
  if "$(brew_bin)" list --cask 2>/dev/null | grep -qx "$name"; then
    skip "brew cask 이미 설치됨: $name"
    return 0
  fi
  info "brew install --cask $name"
  run "$(brew_bin)" install --cask "$name" || warn "brew install --cask $name 실패"
}

# -------------------------------------------------------------- templates ---
# render_template <src> <dest> [KEY=VALUE ...]
# 템플릿 안의 __KEY__ 를 값으로 치환해 dest 로 쓴다.
render_template() {
  local src="$1" dest="$2"
  shift 2
  [[ -f "$src" ]] || die "템플릿이 없습니다: $src"
  local tmp
  tmp="$(mktemp)"
  cp "$src" "$tmp"
  local pair key val
  for pair in "$@"; do
    key="${pair%%=*}"
    val="${pair#*=}"
    val="${val//\\/\\\\}"
    val="${val//&/\\&}"
    val="${val//|/\\|}"
    sed_inplace "s|${key}|${val}|g" "$tmp"
  done
  if [[ "$DRY_RUN" == "1" ]]; then
    info "[dry-run] $src -> $dest"
    rm -f "$tmp"
    return 0
  fi
  mkdir -p "$(dirname "$dest")"
  chmod 0644 "$tmp"
  mv "$tmp" "$dest"
  ok "템플릿 렌더링: $dest"
}

# launchd_install <plist> <label>
# 이미 등록돼 있으면 bootout 후 다시 bootstrap 한다(멱등).
launchd_install() {
  local plist="$1" label="$2"
  if ! plutil -lint "$plist" >/dev/null 2>&1; then
    warn "plist 문법 확인 실패: $plist"
  fi
  if [[ "$DRY_RUN" == "1" ]]; then
    info "[dry-run] launchctl bootstrap gui/$(id -u) $plist"
    return 0
  fi
  launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
  if launchctl bootstrap "gui/$(id -u)" "$plist" 2>/dev/null; then
    ok "launchd 등록: $label"
  else
    warn "launchctl bootstrap 실패: $label"
    info "SSH 세션에서 실행 중이면 GUI 로그인 세션이 없어 실패할 수 있습니다."
    info "대안(재부팅 후에도 유지되지 않음): nohup <명령> >~/Library/Logs/$label.log 2>&1 &"
  fi
  launchctl kickstart -k "gui/$(id -u)/$label" 2>/dev/null || true
}

# --------------------------------------------------------------- guidance ---
print_install_note() {
  printf '\n%s참고%s\n' "$C_HEAD" "$C_RESET"
  local line
  for line in "$@"; do printf '  · %s\n' "$line"; done
  printf '\n'
}
