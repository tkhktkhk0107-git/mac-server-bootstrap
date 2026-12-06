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

| 섹션 | 값 | 출처 |
|------|----|------|
| CPU · GPU 연산 | 사용률 + 2분 스파크라인, SoC 평균 온도 | `host_processor_info`, IORegistry `IOAccelerator` |
| 통합 메모리 | 사용/전체, **GPU / 앱·시스템 / 여유** 분해 막대, 압력 수준 | `host_statistics64`, `kern.memorystatus_vm_pressure_level`, `vm.swapusage`, oMLX `final_ceiling`/`iogpu.wired_limit_mb`, oMLX 로그 |
| | ▸ 세부 정보(드롭다운): GPU 한도, 스왑, oMLX 메모리 가드. 접힌 상태에서도 경고 사유를 한 줄로 표시 | |
| SSD | 여유/전체, 사용률, 읽기·쓰기 속도, 모델명, SMART 상태 | `URLResourceValues`, IORegistry `IOBlockStorageDriver`, `diskutil info disk0`(10분마다) |
| | ▸ 프로젝트 용량 Top 3(드롭다운): `~/Projects` 바로 아래 폴더별 용량, 합계, 다시 계산 버튼 | `du -sk`(10분마다), 경로는 `HEALTH_PROJECTS_DIR` 로 변경 |
| 온도 | 최고 온도와 **센서 이름·분류**, 열 상태(`thermalState`), 펼치면 전체 센서 목록 | IOHID 온도 센서 |
| 로컬 LLM | 서버별 **연결 안 됨 / 조회 실패 / 모델 없음 / 유휴 / 요청 처리 중**, 마지막 정상 확인 시각 | oMLX `/health`, Ollama `/api/ps`, LM Studio `/api/v0/models` |
| | oMLX 요청: 단계(캐시 로드·프리필·메모리 대기·생성 중), 경과 시간, 프리필 진행 토큰, 감속 여부 | oMLX 로그 |
| | 최근 응답 토큰·시간·tok/s, 마지막 오류 | oMLX 로그 |
| 사용 중인 앱 | 앱별 CPU%·RSS 합계 | `ps` |

- 2초마다 갱신(LLM 엔드포인트는 4초)
- 조회가 실패해도 마지막 정상 값을 유지하고 "조회 실패"로 표시한다. 연결 거부는 "연결 안 됨"(서버 꺼짐)으로 구분한다.
- 라이트/다크 모드 자동 대응, Claude 톤(크림 배경 + 코랄 포인트)

### 메모리 숫자 읽는 법

Apple Silicon 은 CPU 와 GPU 가 메모리 하나를 같이 쓴다. **GPU 는 "통합 메모리" 사용량의 일부**다.
LLM 가중치·KV 캐시는 GPU 몫에 들어가므로, "사용 중인 앱"의 oMLX RSS 는 모델 크기보다 훨씬 작게 보인다.
GPU 가 쓸 수 있는 양에는 한도가 있다(기본값: 메모리 36GB 이하 ≈ 2/3, 초과 ≈ 3/4).

### oMLX 요청 상태는 로그로 읽는다

`/api/status`, `/admin/api/*` 는 인증이 필요하다. API 키를 읽지 않기 위해 `~/.omlx/logs/server.log` 를
읽기 전용으로 tail 한다(처음엔 마지막 512KB, 이후 증분, 로테이션 감지). 경로는 `OMLX_LOG` 환경변수로 바꿀 수 있다.

- 프리필 진행은 `Prefill above max_bytes at N tokens` 로그로 계산한다. 이 로그는 메모리 제한에 걸릴 때만 나오므로 제한이 없으면 진행률이 갱신되지 않는다.
- 프리필이 끝났다는 로그가 따로 없어, 진행 토큰이 전체에 도달하면 **생성 중(추정)** 으로 표시한다. 생성 속도는 완료 로그의 tok/s 를 쓴다.
- 대기열 길이는 로그에 없어서 표시하지 않는다. 활성 요청 수는 표시된다.
- oMLX 로그 형식이 바뀌면 해당 항목만 비고 나머지는 동작한다.

## 사용

- 실행하면 **플로팅 창**이 뜬다(항상 위, 모든 Space). 배경을 끌어 옮기면 위치를 기억한다.
- 메뉴바 `✳︎ CPU% · GPU%  최고온도°` 를 클릭하면 창을 숨기거나 다시 띄운다. 요청 처리 중엔 `✍︎` 가 붙는다.
- 메뉴바 아이콘이 노치에 가려지면 Spotlight 에서 `Health` 를 다시 실행하면 창이 뜬다.

## 알아둘 점

- **센서 이름은 기종마다 다르다.** 분류 규칙(`tdie·pacc·eacc → CPU`, `gpu → GPU`)은 `TempReader.classify()` 한 곳에 있다. M4 계열은 GPU 전용 센서가 노출되지 않는다. `tcal`(보정 기준값)은 최고 온도에서 뺀다.
- 온도는 비공개 IOHID API(`IOHIDEventSystemClient*`)를 쓴다. macOS 업데이트로 값이 사라지면 `—` 로 표시된다.
- 감시 앱 목록은 `Sources/main.swift` 의 `watched` 배열에서 추가·수정한다.

## 제거

```bash
pkill -f Health.app/Contents/MacOS/HealthMonitor
osascript -e 'tell application "System Events" to delete login item "Health"'
rm -rf /Applications/Health.app
```
