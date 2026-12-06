#!/usr/bin/env bash
# 03_ai_coding_clis.sh — 코딩 CLI 두 종을 나란히 세팅한다 (Claude Code + OpenAI Codex CLI)
#
# 하는 일
#   1. Claude Code 설치(네이티브 설치 스크립트 → 실패 시 Homebrew cask)
#   2. OpenAI Codex CLI 설치(Homebrew cask → 실패 시 공식 스크립트 → npm)
#   3. 로그인 방법 안내(브라우저 / 헤드리스 / API 키)
#   4. Claude Code 플러그인 4종 선택 설치 (superpowers, Context7, 문서 스킬, ECC)
#      — 설치 전 코드 리뷰 주의사항을 함께 출력한다
#   5. AGENTS.md / CLAUDE.md 템플릿을 프로젝트에 배치
#
# 사용:
#   bash scripts/03_ai_coding_clis.sh [--dry-run] [--project ~/Projects/my-app] [--plugins]
#
# 두 CLI 모두 AGENTS.md 를 읽는다. Claude Code 는 CLAUDE.md 도 읽으므로
# CLAUDE.md 에서 `@AGENTS.md` 로 가져오게 해 지침을 한 곳에서만 관리한다.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

PROJECT_DIR=""
DO_PLUGINS=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)  DRY_RUN=1 ;;
    --yes|-y)   ASSUME_YES=1 ;;
    --plugins)  DO_PLUGINS=1 ;;
    --project)  PROJECT_DIR="${2:-}"; shift ;;
    --project=*) PROJECT_DIR="${1#*=}" ;;
    -h|--help)  sed -n '2,20p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "알 수 없는 옵션: $1" ;;
  esac
  shift
done

assert_macos

# 1) Claude Code --------------------------------------------------------------
step "1/5  Claude Code"
if have claude; then
  ok "이미 설치됨: $(command -v claude)  $(claude --version 2>/dev/null || echo '')"
else
  info "네이티브 설치(자동 업데이트 지원)를 먼저 시도합니다. npm 설치 방식은 더 이상 권장되지 않습니다."
  if run_shell 'curl -fsSL https://claude.ai/install.sh | bash'; then
    ok "설치 완료"
  else
    warn "네이티브 설치 실패 — Homebrew cask 로 대체합니다(자동 업데이트 없음)."
    brew_install_cask claude-code
  fi
  info "PATH 반영을 위해 새 터미널을 열거나: source ~/.zshrc"
fi

# 2) OpenAI Codex CLI ---------------------------------------------------------
step "2/5  OpenAI Codex CLI"
if have codex; then
  ok "이미 설치됨: $(command -v codex)  $(codex --version 2>/dev/null || echo '')"
else
  info "Homebrew cask 는 Node 없이 설치되고 셸 완성도 함께 넣어 줍니다."
  if brew_bin >/dev/null && run "$(brew_bin)" install --cask codex; then
    ok "설치 완료(cask)"
  elif run_shell 'curl -fsSL https://chatgpt.com/codex/install.sh | sh'; then
    ok "설치 완료(공식 스크립트)"
  else
    warn "앞선 방법이 실패했습니다. Node 가 있다면 npm 경로를 씁니다."
    if have npm; then
      run npm install -g @openai/codex || warn "npm 설치 실패"
    else
      fail "Codex CLI 설치 실패 — Node 도 없습니다. https://github.com/openai/codex/releases 의 바이너리를 쓰세요."
    fi
  fi
fi
info "한 기계에 한 가지 설치 방법만 유지하세요. npm 과 cask 를 섞으면 업데이트가 어긋납니다."

# 3) 로그인 안내 --------------------------------------------------------------
step "3/5  로그인"
if have claude; then
  info "Claude Code: 'claude' 실행 → 브라우저 로그인 (Pro/Max/Team/Enterprise 또는 Console 계정 필요)"
  info "  헤드리스/원격: claude setup-token 으로 장기 토큰 발급 → export CLAUDE_CODE_OAUTH_TOKEN=..."
  info "  또는 API 과금: export ANTHROPIC_API_KEY=... (키를 셸 히스토리에 남기지 말 것)"
fi
if have codex; then
  info "Codex CLI: 'codex login' (ChatGPT 구독으로 과금) 또는 API 키 과금"
  info "  헤드리스: codex login --device-auth  (ChatGPT 보안 설정에서 기기 코드 로그인을 먼저 허용)"
  info "  API 키: printenv OPENAI_API_KEY | codex login --with-api-key   (표준입력으로 넘겨 히스토리에 남기지 않음)"
  info "  확인: codex login status   /  codex doctor"
  warn "OPENAI_API_KEY 가 셸에 export 되어 있으면 구독 로그인보다 우선해 API 과금이 됩니다."
fi
info "서버(원격)에서 브라우저가 안 열리면: ssh -L 1455:localhost:1455 <user>@<host> 후 codex login"

# 4) 플러그인(선택) -----------------------------------------------------------
step "4/5  Claude Code 플러그인 (선택)"
print_install_note \
  "플러그인은 '설정 파일'이 아니라 실행되는 코드입니다. 훅(hook)은 셸 명령을 실행합니다." \
  "설치 전에 저장소의 hooks/·scripts/ 를 열어 무엇이 실행되는지 확인하세요." \
  "범위(scope)는 처음엔 project 또는 local 로 두고, 확신이 들면 user 로 넓히세요." \
  "컨텍스트 비용은 'claude plugin details <name>' 의 Always-on 줄로 확인합니다."

if [[ "$DO_PLUGINS" != "1" ]]; then
  skip "기본은 건너뜁니다. --plugins 로 재실행하면 설치를 시도합니다."
  info "세션 안에서 직접 설치하려면 Claude Code 실행 후:"
  printf '      /plugin marketplace add anthropics/skills\n'
  printf '      /plugin install document-skills@anthropic-agent-skills\n'
  printf '      /plugin marketplace add upstash/context7\n'
  printf '      /plugin install context7@context7-marketplace\n'
  printf '      /plugin marketplace add https://github.com/affaan-m/ECC\n'
  printf '      /plugin install ecc@ecc\n'
  printf '      /plugin install superpowers@claude-plugins-official\n'
else
  if ! have claude; then
    warn "claude CLI 가 없어 플러그인을 설치할 수 없습니다."
  else
    install_plugin() {  # <marketplace-source> <plugin@marketplace>
      local source="$1" spec="$2"
      if claude plugin list 2>/dev/null | grep -q "${spec%@*}"; then
        skip "이미 설치됨: ${spec}"
        return 0
      fi
      info "marketplace add: $source"
      claude plugin marketplace add "$source" >/dev/null 2>&1 || warn "marketplace 등록 실패: $source"
      info "install: $spec"
      if claude plugin install "$spec" >/dev/null 2>&1; then
        ok "설치: $spec"
      else
        warn "셸에서 설치 실패(구버전 CLI 가능). 세션에서 '/plugin install ${spec}' 을 실행하세요."
      fi
    }
    # i) Anthropic 공식 문서 스킬(PDF/DOCX/PPTX/XLSX 생성·편집)
    install_plugin "anthropics/skills" "document-skills@anthropic-agent-skills"
    # ii) superpowers — TDD·디버깅·계획 수립 방법론을 스킬로 강제
    install_plugin "" "superpowers@claude-plugins-official"
    # iii) Context7 — 라이브러리 최신 문서 조회(MCP)
    install_plugin "upstash/context7" "context7@context7-marketplace"
    # iv) ECC(everything-claude-code) — 에이전트·스킬 대량 묶음. 훅 28개가 돌므로 먼저 읽어볼 것
    install_plugin "https://github.com/affaan-m/ECC" "ecc@ecc"
    print_install_note \
      "ECC 는 훅이 28개 등록되어 세션 시작 시 최대 8,000자 컨텍스트를 주입합니다." \
      "줄이려면: export ECC_SESSION_START_MAX_CHARS=2000  또는  ECC_SESSION_START_CONTEXT=off" \
      "훅 강도: export ECC_HOOK_PROFILE=minimal  (기본 standard)" \
      "ECC 설치 경로를 두 개(플러그인 + 수동 복사) 겹치면 훅이 두 번 돕니다. 하나만 쓰세요." \
      "Context7 은 설치 후 'claude' 세션에서 /mcp 로 브라우저 로그인을 한 번 해야 합니다."
  fi
fi

# 5) AGENTS.md / CLAUDE.md ----------------------------------------------------
step "5/5  프로젝트 지침 파일"
if [[ -n "$PROJECT_DIR" ]]; then
  [[ -d "$PROJECT_DIR" ]] || die "프로젝트 디렉터리가 없습니다: $PROJECT_DIR"
  if [[ -f "$PROJECT_DIR/AGENTS.md" ]]; then
    skip "이미 있습니다: $PROJECT_DIR/AGENTS.md (덮어쓰지 않음)"
  else
    run cp "$REPO_DIR/templates/AGENTS.md.example" "$PROJECT_DIR/AGENTS.md"
    ok "생성: $PROJECT_DIR/AGENTS.md"
  fi
  if [[ -f "$PROJECT_DIR/CLAUDE.md" ]]; then
    skip "이미 있습니다: $PROJECT_DIR/CLAUDE.md (덮어쓰지 않음)"
  else
    run cp "$REPO_DIR/templates/CLAUDE.md.example" "$PROJECT_DIR/CLAUDE.md"
    ok "생성: $PROJECT_DIR/CLAUDE.md"
  fi
  info "심볼릭 링크로 하나만 유지하는 방법도 있습니다: cd $PROJECT_DIR && ln -sf AGENTS.md CLAUDE.md"
else
  skip "--project 미지정"
  info "프로젝트마다: cp templates/AGENTS.md.example <프로젝트>/AGENTS.md"
  info "Claude Code 는 CLAUDE.md, Codex 는 AGENTS.md 를 자동으로 읽습니다(둘 다 AGENTS.md 를 읽기도 함)."
  info "한 곳만 고치고 싶으면: ln -sf AGENTS.md CLAUDE.md  (CLAUDE.md 는 @AGENTS.md import 를 써도 됨)"
fi

step "요약"
for c in claude codex opencode hermes; do
  if have "$c"; then ok "$c: $(command -v "$c")"; else skip "$c : 미설치(선택)"; fi
done
todo "재부팅 전 확인: bash scripts/verify.sh"
