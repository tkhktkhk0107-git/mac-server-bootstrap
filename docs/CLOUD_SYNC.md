# 클라우드 동기화 원칙 — 동기화 앱 폴더에 두지 않는다

서버(상시 구동 Mac)에서 OneDrive·Google Drive·Dropbox **동기화 앱의 폴더를 작업 공간으로 쓰지 않는다.**
대신 **API / CLI(rclone) / MCP** 로 필요할 때 주고받는다.

---

## 왜 동기화 폴더가 서버에서 위험한가

| 문제 | 실제로 일어나는 일 |
|------|--------------------|
| **오삭제 전파** | 한쪽에서 파일을 지우면 다른 쪽에서도 지워진다. 에이전트가 정리 스크립트를 돌리면 되돌릴 수 없다. |
| **양방향 충돌** | 같은 파일을 두 프로세스가 쓰면 `file (충돌 사본).ext` 가 쌓인다. |
| **플레이스홀더(스트리밍) 파일** | macOS 는 `~/Library/CloudStorage/...` 에 내용 없이 자리만 두는 파일을 만든다. 읽으면 그때 내려받는다 → 배치 작업이 수십 초씩 멈추고, 오프라인·API 장애 시 실패한다. |
| **즉시 응답 확인 불가** | "올렸다"는 로컬 캐시 기준이다. 실제 클라우드 반영은 몇 초~몇 분 뒤다. |
| **git 저장소 손상** | `.git` 내부 파일을 동기화 앱이 재배치하면 저장소가 깨진다. |
| **메타데이터 오염** | `.DS_Store`, `desktop.ini`, `~$*` 잠금 파일이 섞인다. |
| **인덱싱 폭주** | 수만 개 파일을 동기화하려고 CPU·네트워크를 상시 소모한다. |

---

## 대안 3가지

### 1) rclone (가장 실용적)

```bash
brew install rclone

# 원격 설정(브라우저 인증 1회)
rclone config        # n → 이름 입력 → 스토리지 종류 선택(onedrive / drive) → 인증

# 목록 확인
rclone ls remote:path | head

# 먼저 반드시 dry-run
rclone copy ~/Projects/report remote:reports/2026-12 --dry-run -v

# 실제 전송 — 삭제는 하지 않는다(copy). 삭제 동기화는 sync 이며 위험하다.
rclone copy ~/Projects/report remote:reports/2026-12 --progress

# 전송 검증(체크섬)
rclone check ~/Projects/report remote:reports/2026-12 --one-way
```

- `sync` 는 원격에서 파일을 **지운다**. 자동화에 넣지 말고, 넣을 때는 `--dry-run` 로그를 남긴다.
- `--transfers 4 --checkers 8` 정도가 서버에 무리 없다.
- 한글 파일명은 `--local-encoding None` 없이도 대체로 정상이나, 깨지면 이 옵션을 쓴다.

정기 실행은 launchd 로:

```xml
<!-- ~/Library/LaunchAgents/com.local.rclone-report.plist (요지) -->
<key>StartCalendarInterval</key>
<dict><key>Hour</key><integer>3</integer><key>Minute</key><integer>30</integer></dict>
<key>ProgramArguments</key>
<array>
  <string>/opt/homebrew/bin/rclone</string>
  <string>copy</string>
  <string>/Users/<USER>/Projects/report</string>
  <string>remote:reports/latest</string>
  <string>--log-file</string>
  <string>/Users/<USER>/Library/Logs/rclone-report.log</string>
</array>
```

### 2) API / MCP

- Google Drive: 서비스 계정 또는 OAuth 클라이언트로 파일 ID 단위 접근. 에이전트에는 **읽기 전용 범위**부터 준다.
- Microsoft Graph: `/me/drive/items/{id}/content` 로 특정 파일만 받는다.
- MCP 서버(드라이브·노션·슬랙 등)를 붙이면 에이전트가 "필요한 파일만" 요청하게 되어 동기화 폴더 없이 같은 일을 한다.

핵심: **전체 트리를 미러링하지 않고, 파일 단위로 명시적으로 주고받는다.**

### 3) CLI 가 이미 있는 서비스는 CLI 로

| 대상 | 도구 |
|------|------|
| GitHub | `gh`, `git` |
| Google Drive | `rclone`, `gcloud storage` |
| S3 호환 | `aws s3`, `mc` |
| OneDrive(비즈니스) | `rclone` |

---

## 그래도 동기화 폴더를 써야 한다면

- 서버에서는 **읽기 전용**으로만 마운트하거나, 동기화 대상 폴더를 **하나로 한정**한다.
- `~/.git`, `node_modules`, `.venv`, 모델 캐시는 동기화 제외 목록에 넣는다.
- 에이전트의 쓰기 작업 경로를 동기화 폴더 밖으로 둔다.
- 백업이 목적이라면 동기화가 아니라 **스냅샷**(`restic`, `rsync --link-dest`, Time Machine)을 쓴다.

---

## 판단 기준 한 줄

> **"여러 기기에서 사람이 동시에 편집하는 문서"** → 동기화 폴더.
> **"서버가 만들어 내는 산출물·코드·데이터"** → git 또는 rclone/API 로 단방향 전송.
