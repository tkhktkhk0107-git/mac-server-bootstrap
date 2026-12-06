#!/usr/bin/env bash
# 01_base.sh — 서버로 쓰기 위한 기본 개발 도구 설치 (멱등)
#
# 설치: Homebrew, Xcode Command Line Tools, tmux, jq, ripgrep, uv(+Python),
#       Tailscale, 그리고 Git 전역 설정 상태 점검
#
# 사용:
#   bash scripts/01_base.sh              # 실제 실행
#   bash scripts/01_base.sh --dry-run    # 무엇을 할지 출력만
#   ASSUME_YES=1 bash scripts/01_base.sh # 확인 없이 진행
#
# 관리자 암호를 한 번 묻는다(Homebrew 설치, Tailscale 데몬 등록).
# Apple Silicon(M1~) + macOS 14 이상을 기준으로 한다.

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

FORMULAS=(git tmux jq ripgrep uv)
# 필요하면 공백으로 구분해 추가한다. 예: MSB_EXTRA_FORMULAS="gh htop watch fzf"
read -r -a EXTRA_FORMULAS <<< "${MSB_EXTRA_FORMULAS:-gh htop}"

PYTHON_VERSION="${MSB_PYTHON_VERSION:-3.12}"

# 1) Xcode Command Line Tools -------------------------------------------------
step "1/7  Xcode Command Line Tools"
if xcode-select -p >/dev/null 2>&1; then
  ok "이미 설치됨: $(xcode-select -p)"
else
  info "설치를 시작합니다. GUI 확인 창이 뜨면 '설치'를 누르세요."
  info "끝난 뒤 이 스크립트를 다시 실행하세요."
  run xcode-select --install || true
  warn "'xcode-select --install' 은 창에서 사람이 눌러야 진행됩니다. 완료 후 재실행이 필요합니다."
fi

# 2) Homebrew -----------------------------------------------------------------
step "2/7  Homebrew"
if brew_bin >/dev/null; then
  ok "이미 설치됨: $(brew_bin)"
else
  info "Homebrew 설치에는 관리자 암호가 필요합니다."
  need_sudo "Homebrew 설치"
  run_shell 'NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"' \
    || die "Homebrew 설치 실패. https://brew.sh 안내를 따르세요."
fi

# 셸 PATH 점검: brew 를 찾았는데 shellenv 가 빠져 있으면 안내만 한다(파일 수정은 하지 않음).
if ! have brew && brew_bin >/dev/null && [[ "$DRY_RUN" != "1" ]]; then
  warn "brew 가 PATH 에 없습니다. ~/.zshrc 에 아래 줄을 추가하세요:"
  printf '      eval "$(/opt/homebrew/bin/brew shellenv)"\n'
fi

if [[ "$DRY_RUN" != "1" ]] && ! have brew; then
  die "Homebrew 가 PATH 에 없어 다음 단계로 갈 수 없습니다. 새 터미널을 열고 재실행하세요."
fi

# 3) 기본 패키지 --------------------------------------------------------------
step "3/7  기본 패키지"
for f in "${FORMULAS[@]}" "${EXTRA_FORMULAS[@]}"; do
  [[ -z "$f" ]] && continue
  brew_install_formula "$f"
done

# 4) uv / Python --------------------------------------------------------------
step "4/7  uv 와 Python"
if have uv; then
  ok "uv: $(uv --version 2>/dev/null || echo '버전 확인 실패')"
  info "Python ${PYTHON_VERSION} 설치/확인"
  run uv python install "$PYTHON_VERSION" || warn "uv python install 실패 — 필요할 때 다시 실행하세요."
else
  warn "uv 를 찾지 못했습니다(3단계 설치 실패 가능). 나중에 'brew install uv' 로 설치하세요."
fi
# uv tool 로 설치한 CLI 가 들어가는 곳
run mkdir -p "$HOME/.local/bin"
case ":$PATH:" in
  *":$HOME/.local/bin:"*) : ;;
  *) warn "$HOME/.local/bin 이 PATH 에 없습니다. ~/.zshrc 에 추가: export PATH=\"\$HOME/.local/bin:\$PATH\"" ;;
esac

# 5) Git 설정 점검 ------------------------------------------------------------
step "5/7  Git 전역 설정"
git_user="$(git config --global user.name 2>/dev/null || true)"
git_mail="$(git config --global user.email 2>/dev/null || true)"
if [[ -n "$git_user" && -n "$git_mail" ]]; then
  ok "user.name=$git_user  user.email=$git_mail"
else
  warn "Git 사용자 정보가 비어 있습니다. 커밋이 거부되므로 직접 지정하세요:"
  printf '      git config --global user.name  "<YOUR NAME>"\n'
  printf '      git config --global user.email "<YOUR EMAIL>"\n'
fi
if [[ "$(git config --global init.defaultBranch 2>/dev/null || true)" != "main" ]]; then
  info "init.defaultBranch=main 으로 맞춥니다."
  run git config --global init.defaultBranch main
fi

# 6) Tailscale ----------------------------------------------------------------
step "6/7  Tailscale"
if have tailscale || [[ -d "/Applications/Tailscale.app" ]]; then
  ok "Tailscale 이미 설치됨"
  have tailscale && info "상태: $(tailscale status 2>/dev/null | head -1 || echo '데몬 미기동')"
else
  info "GUI 로그인 없이도 뜨는 standalone 데몬(tailscaled) 설치를 먼저 시도합니다."
  if brew_bin >/dev/null && run "$(brew_bin)" install tailscale; then
    need_sudo "tailscaled 시스템 데몬 등록"
    run sudo tailscaled install-system-daemon || warn "tailscaled 데몬 등록 실패"
  else
    warn "formula 설치 실패 — 메뉴바 앱(cask)으로 대체합니다."
    brew_install_cask tailscale
    info "메뉴바 앱은 '로그인 항목'이 켜져 있어야 재부팅 후 자동 연결됩니다."
  fi
fi
info "다음 단계(직접 실행): sudo tailscale up --ssh   # 브라우저 인증 1회"

# 7) 마무리 -------------------------------------------------------------------
step "7/7  정리"
run mkdir -p "$HOME/Projects" "$HOME/Models" "$HOME/Library/Logs"

step "완료"
ok "기본 도구 설치 단계 끝"
todo "새 터미널을 열어 PATH 를 반영하세요."
todo "다음: bash scripts/02_power_server.sh   (전원·원격 접속 설정)"
todo "그 다음: bash scripts/03_ai_local.sh    (로컬 AI 스택)"
