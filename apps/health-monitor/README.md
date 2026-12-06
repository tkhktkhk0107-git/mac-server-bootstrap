# ✳︎ Health — 메뉴바 헬스 모니터

에이전트 서버가 **지금 얼마나 바쁜지**를 한눈에 보는 작은 macOS 앱.
SwiftUI 단일 파일, 외부 의존성 없음, 관리자 권한·API 키 불필요.

## 설치

```bash
bash scripts/04_health_monitor.sh --login-item   # 빌드 → /Applications 설치 → 로그인 항목 등록 → 실행
bash scripts/04_health_monitor.sh --install      # 로그인 항목 없이 설치만
bash scripts/04_health_monitor.sh                # 빌드만 (apps/health-monitor/build/Health.app)
```

요구: Apple Silicon, macOS 14+, Xcode Command Line Tools(`swiftc`).

## 보여주는 것

| 영역 | 값 | 출처 |
|------|----|------|
| CPU | 사용률 + 2분 스파크라인, SoC 다이 온도 | `host_processor_info`, IOHID 온도 센서(`tdie*`) |
| GPU | 사용률 + 스파크라인, GPU 메모리 | IORegistry `IOAccelerator` → `PerformanceStatistics` |
| Memory | 사용량 / 전체 | `host_statistics64` (Activity Monitor 의 "사용된 메모리"와 유사) |
| Temp | 센서 최고값, thermal state 배지 | IOHID, `ProcessInfo.thermalState` |
| 모델 | 로드된 LLM·메모리 | oMLX `:8000/health`, Ollama `:11434/api/ps`, LM Studio `:1234/api/v0/models` |
| 사용 중인 앱 | 앱별 CPU%·RSS 합계 | `ps` — oMLX, Ollama, LM Studio, llama.cpp, MLX, vLLM, Claude Code, Codex, OpenCode, Streamlit |

- 2초마다 갱신(LLM 엔드포인트는 4초)
- 라이트/다크 모드 자동 대응, Claude 톤(크림 배경 + 코랄 포인트)

## 사용

- 실행하면 화면 우상단에 **플로팅 창**이 뜬다(항상 위, 모든 Space). 배경을 끌어 옮기면 위치를 기억한다.
- 메뉴바 `✳︎ CPU% · GPU%  최고온도°` 를 클릭하면 창을 숨기거나 다시 띄운다.
- 메뉴바 아이콘이 노치에 가려지면 Spotlight 에서 `Health` 를 다시 실행하면 창이 뜬다.

## 알아둘 점

- **GPU 온도 없음(M4 계열)**: IOHID 에 GPU 전용 센서가 노출되지 않아 GPU 카드에는 GPU 메모리를 대신 표시한다.
- **oMLX 는 인증 없는 `/health` 만 읽는다** → 기본 모델 1개와 로드 개수까지만 보인다. API 키는 읽지 않는다.
- 온도는 비공개 IOHID API(`IOHIDEventSystemClient*`)를 쓴다. macOS 업데이트로 값이 사라지면 `—` 로 표시된다.
- 감시 앱 목록은 `Sources/main.swift` 의 `watched` 배열에서 추가·수정한다.

## 제거

```bash
pkill -f Health.app/Contents/MacOS/HealthMonitor
osascript -e 'tell application "System Events" to delete login item "Health"'
rm -rf /Applications/Health.app
```
