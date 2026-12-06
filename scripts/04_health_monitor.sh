#!/usr/bin/env bash
# 04_health_monitor.sh — 메뉴바 헬스 모니터(Health.app) 빌드·설치 (선택 단계)
#
# 하는 일
#   1. apps/health-monitor/Sources/main.swift 를 swiftc 로 빌드 → Health.app 번들
#   2. ad-hoc 서명 후 /Applications/Health.app 으로 설치(--install)
#   3. 로그인 항목 등록(--login-item) — 재로그인 시 자동 실행
#
# 보여주는 것: CPU·GPU 사용률(2분 스파크라인), 메모리, SoC 온도, thermal state,
#             로컬 LLM(oMLX /health · Ollama /api/ps · LM Studio) 로드 상태,
#             oMLX·Claude Code·Codex·OpenCode 등 앱별 CPU/RSS
#
# 사용:
#   bash scripts/04_health_monitor.sh [--dry-run] [--install] [--login-item] [--open]
#
# 관리자 암호 불필요. 키·토큰을 읽지 않는다(인증 없는 엔드포인트만 조회).

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

DO_INSTALL=0
DO_LOGIN=0
DO_OPEN=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)    DRY_RUN=1 ;;
    --yes|-y)     ASSUME_YES=1 ;;
    --install)    DO_INSTALL=1 ;;
    --login-item) DO_INSTALL=1; DO_LOGIN=1 ;;
    --open)       DO_OPEN=1 ;;
    -h|--help)    sed -n '2,17p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "알 수 없는 옵션: $1" ;;
  esac
  shift
done

assert_macos

APP_SRC="$REPO_DIR/apps/health-monitor"
BUILD_APP="$APP_SRC/build/Health.app"
DEST_APP="/Applications/Health.app"
APP_NAME="Health"

# ------------------------------------------------------------------ build ---
step "빌드"
have swiftc || die "swiftc 가 없습니다. 먼저 scripts/01_base.sh (Xcode CLT) 를 실행하세요."
info "$(swiftc --version 2>&1 | head -1)"

run rm -rf "$BUILD_APP"
run mkdir -p "$BUILD_APP/Contents/MacOS" "$BUILD_APP/Contents/Resources"
run swiftc -O -swift-version 5 -target arm64-apple-macos14 \
  -framework AppKit -framework SwiftUI -framework IOKit \
  "$APP_SRC/Sources/main.swift" -o "$BUILD_APP/Contents/MacOS/HealthMonitor"

if [[ "$DRY_RUN" == "1" ]]; then
  printf '%s [dry-run]%s write %s\n' "$C_DIM" "$C_RESET" "$BUILD_APP/Contents/Info.plist"
else
  cat > "$BUILD_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>${APP_NAME}</string>
  <key>CFBundleIdentifier</key><string>local.healthmonitor</string>
  <key>CFBundleExecutable</key><string>HealthMonitor</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
PLIST
fi
run codesign --force -s - "$BUILD_APP" >/dev/null 2>&1 || warn "ad-hoc 서명 실패(실행에는 지장 없을 수 있음)"
ok "빌드 완료: $BUILD_APP"

# ---------------------------------------------------------------- install ---
if [[ "$DO_INSTALL" == "1" ]]; then
  step "설치 → $DEST_APP"
  if pgrep -f "$DEST_APP/Contents/MacOS/HealthMonitor" >/dev/null 2>&1; then
    run pkill -f "$DEST_APP/Contents/MacOS/HealthMonitor" || true
    run sleep 1
  fi
  run rm -rf "$DEST_APP"
  run cp -R "$BUILD_APP" "$DEST_APP"
  ok "설치 완료"
  DO_OPEN=1
else
  skip "설치 생략 (--install 로 /Applications 에 설치)"
fi

# ------------------------------------------------------------- login item ---
if [[ "$DO_LOGIN" == "1" ]]; then
  step "로그인 항목"
  existing="$(osascript -e 'tell application "System Events" to get the name of every login item' 2>/dev/null || true)"
  if [[ ", $existing," == *", $APP_NAME,"* ]]; then
    skip "이미 등록됨: $APP_NAME"
  else
    run osascript -e "tell application \"System Events\" to make login item at end with properties {path:\"$DEST_APP\", hidden:false}" >/dev/null \
      && ok "등록 완료 (시스템 설정 → 일반 → 로그인 항목에서 해제 가능)" \
      || warn "등록 실패 — '시스템 설정 → 개인정보 보호 → 자동화'에서 System Events 접근을 허용하세요."
  fi
fi

# ------------------------------------------------------------------- open ---
if [[ "$DO_OPEN" == "1" ]]; then
  target="$BUILD_APP"; [[ "$DO_INSTALL" == "1" ]] && target="$DEST_APP"
  run open "$target"
  ok "실행: 화면 우상단 플로팅 창 + 메뉴바 ✳︎ 아이콘"
fi
