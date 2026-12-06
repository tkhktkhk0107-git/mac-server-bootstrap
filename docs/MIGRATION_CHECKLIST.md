# 16GB → 48GB 마이그레이션 체크리스트

Apple Silicon Mac(16GB)에서 돌던 로컬 AI 서버를 48GB 기기로 옮길 때의 순서.
핵심은 **한 번에 다 옮기지 않고, 검증 가능한 단위로 끊는 것**과
**옛 기기를 지우지 않고 롤백 창을 남기는 것**이다.

> 전제: 두 기기의 macOS 버전이 같고, 사용자 계정 이름(home 경로)이 같으면 가장 편하다.
> 계정 이름이 다르면 launchd·plist·스크립트에 박힌 `/Users/<이름>` 경로를 전부 다시 렌더링해야 한다.

---

## 0. 준비 (옛 기기에서, 10분)

```bash
# 두 기기에서 같은 값이어야 하는 것 확인
sw_vers -productVersion
whoami; echo "$HOME"
uname -m                      # arm64 여야 함

# 옛 기기 상태 스냅샷을 한 폴더에 모아 둔다
mkdir -p ~/migration-snapshot
brew bundle dump --file ~/migration-snapshot/Brewfile --force
brew services list      > ~/migration-snapshot/brew-services.txt
launchctl list | grep -v 'com.apple' > ~/migration-snapshot/launchctl-user.txt
crontab -l             > ~/migration-snapshot/crontab.txt 2>/dev/null || true
sudo pmset -g custom   > ~/migration-snapshot/pmset.txt
system_profiler SPHardwareDataType > ~/migration-snapshot/hardware.txt
ls -la ~/Library/LaunchAgents > ~/migration-snapshot/launchagents.txt
du -sh ~/.cache/huggingface ~/Models 2>/dev/null > ~/migration-snapshot/model-sizes.txt
cat ~/migration-snapshot/model-sizes.txt
```

모델 캐시 크기를 먼저 확인한다. 20~80GB면 USB-C SSD나 같은 LAN 의 `rsync` 가 낫고,
그보다 작으면 다시 받는 편이 빠를 수 있다.

---

## 1. 옛 16GB 기기 — 백업 항목

| # | 항목 | 경로 | 왜 필요한가 |
|---|------|------|--------------|
| 1 | Homebrew 패키지 목록 | `~/migration-snapshot/Brewfile` | 새 기기에서 한 줄 복원 |
| 2 | launchd 사용자 에이전트 | `~/Library/LaunchAgents/*.plist` | 자동화의 뼈대. 경로 치환 필요 |
| 3 | oMLX 설정 | `~/.omlx/` (`settings.json`, `logs/`) | 모델 디렉터리·메모리 상한·포트 |
| 4 | 모델 캐시 | `~/.cache/huggingface/hub/`, oMLX 모델 폴더 | 재다운로드 시간 절약(수십 GB) |
| 5 | OpenCode | `~/.config/opencode/`, `~/.local/share/opencode/` | 프로바이더·세션·MCP 설정 |
| 6 | Hermes | `~/.hermes/` — 단 `~/.hermes/hermes-agent/` 는 제외 | 데이터·메모리·스킬만. 코드는 새로 설치 |
| 7 | Codex CLI | `~/.codex/` (`config.toml`, `auth.json`) | 모델·샌드박스 설정 |
| 8 | Claude Code | `~/.claude/`, `~/.claude.json` | 설정·프로젝트 기록 |
| 9 | SSH | `~/.ssh/` (권한 700, 키 600) | 원격 접속·git |
| 10 | Git | `~/.gitconfig`, `~/.config/git/` | 이름·서명·별칭 |
| 11 | 셸 | `~/.zshrc`, `~/.zprofile`, `~/.config/` | PATH·환경변수 |
| 12 | tmux | `~/.tmux.conf`, `~/.tmux/plugins/` | 서버 세션 유지 |
| 13 | 프로젝트 | `~/Projects/*` | **git 원격이 있으면 clone**, 없으면 rsync |
| 14 | 로컬 스크립트 | `~/bin/`, `/usr/local/bin/` 에 직접 넣은 것 | 재현 안 되는 도구들 |
| 15 | cron | `crontab -l` | launchd 로 옮기는 김에 정리 |
| 16 | Tailscale 노드 정보 | `tailscale status`, `tailscale netcheck` | MagicDNS 이름 유지 |

### 백업 실행 예

```bash
# 1) 설정류만 한 파일로(모델·세션 제외)
cd ~
tar -czf ~/migration-snapshot/dotfiles.tgz \
  .zshrc .zprofile .gitconfig .tmux.conf .ssh .codex .claude .claude.json \
  .config/opencode .omlx/settings.json 2>/dev/null

# 2) launchd 정의
cp -a ~/Library/LaunchAgents ~/migration-snapshot/LaunchAgents

# 3) 모델 캐시 — 새 기기로 직접 (예: <NEW_MAC_LAN_IP>)
rsync -avh --progress --info=progress2 \
  ~/.cache/huggingface/hub/ new-mac:~/.cache/huggingface/hub/

# 4) 프로젝트 — git 이 살아 있는 것부터
for d in ~/Projects/*/; do
  if [ -d "$d/.git" ]; then echo "git: $d"; else echo "rsync 필요: $d"; fi
done
```

체크:

- [ ] `Brewfile` 생성됨
- [ ] `LaunchAgents` 사본 있음
- [ ] 모델 캐시 크기 파악(전송 vs 재다운로드 결정)
- [ ] git 원격이 없는 프로젝트 목록 작성
- [ ] `~/.ssh` 백업(암호화된 저장소/USB 에)
- [ ] 옛 기기에서 실행 중인 자동화 목록 확인(`launchctl list`)

---

## 2. 새 48GB 기기 — 복원 순서

순서를 바꾸면 나중에 다시 해야 한다. 특히 **Homebrew → 도구 → 설정 → 데이터 → 검증 → 서비스 기동** 순서를 지킨다.

전제: **클린 설치 + 데이터만 선택 이관**. 마이그레이션 어시스턴트로 통째 복제하지 않는다(이유와 절차는 [§3](#3-트러블-최소화-절차-클린-설치--데이터-선배치)).

### 2-1. OS·기본 도구

```bash
# 1) macOS 최신으로 업데이트 (oMLX 는 macOS 15+ 권장)
# 2) Xcode Command Line Tools
xcode-select --install
# 3) 이 저장소
git clone https://github.com/tkhktkhk0107-git/mac-server-bootstrap.git ~/Projects/mac-server-bootstrap
cd ~/Projects/mac-server-bootstrap
bash scripts/01_base.sh
```

### 2-2. 패키지 복원

```bash
brew bundle install --file ~/migration-snapshot/Brewfile
brew services list           # 옛 기기와 비교
```

- [ ] `brew bundle check --file ~/migration-snapshot/Brewfile` 가 통과
- [ ] 셸을 새로 열어 `brew`, `uv`, `tmux`, `rg`, `jq` 가 잡힘

### 2-3. 설정 복원

```bash
tar -xzf ~/migration-snapshot/dotfiles.tgz -C ~
chmod 700 ~/.ssh && chmod 600 ~/.ssh/id_* 2>/dev/null
chmod 600 ~/.codex/auth.json ~/.claude.json 2>/dev/null
```

주의: **`~/.ssh/known_hosts` 는 그대로 두면 경고가 난다.** 새 기기에서 처음 접속할 때 확인 후 수락.

- [ ] `ssh -T git@github.com` 이 인사말을 출력
- [ ] `git config --global --list` 에 이름·이메일
- [ ] `~/.zshrc` 의 PATH 에 `/opt/homebrew/bin`, `~/.local/bin` 포함

### 2-4. 로컬 AI 스택

```bash
bash scripts/03_ai_local.sh --with-launchd
omlx serve --model-dir ~/Models --memory-guard-gb 34    # 또는 brew services start omlx
curl -s http://127.0.0.1:8000/v1/models | head
```

- [ ] oMLX 가 8000 포트에서 응답
- [ ] 모델 목록에 옮긴 모델이 보임
- [ ] `~/.omlx/settings.json` 의 `model_dir` 이 새 경로와 일치

### 2-5. launchd 에이전트 재등록

```bash
for f in ~/Library/LaunchAgents/*.plist; do echo "== $f"; plutil -p "$f" | head -20; done
```

옛 home 경로가 박혀 있으면 그대로 부트스트랩하지 말고 **다시 렌더링**한다.

```bash
# 예: 경로 치환 후 재등록
sed -i.bak 's|/Users/<OLD_USER>|/Users/<NEW_USER>|g' ~/Library/LaunchAgents/*.plist
launchctl bootout gui/$(id -u) ~/Library/LaunchAgents/<label>.plist 2>/dev/null || true
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/<label>.plist
launchctl kickstart -k gui/$(id -u)/<label>
```

- [ ] `launchctl list | grep -v com.apple` 가 옛 기기와 같은 라벨 집합
- [ ] 각 에이전트 로그에 새 실행 기록(`~/Library/Logs/...`)
- [ ] 한 번 실패한 라벨은 `launchctl print gui/$(id -u)/<label>` 의 `last exit code` 확인

### 2-6. 전원·원격

```bash
bash scripts/02_power_server.sh
bash scripts/verify.sh
```

- [ ] FileVault 정책 결정(켜 둘 거면 재부팅은 콘솔에서)
- [ ] SSH 켜짐, 22번 LISTEN
- [ ] Tailscale 연결됨

---

## 3. 트러블 최소화 절차 (클린 설치 + 데이터 선배치)

이관에서 실제로 시간을 잡아먹는 것은 "복사"가 아니라 **순서**다.
서비스가 먼저 뜨고 데이터가 나중에 오면, 빈 DB가 새로 만들어지고 그 위에 스키마가 잡혀 원본과 갈라진다.
아래 7개 규칙을 순서대로 지키면 대부분의 사고를 피한다.

### 3-1. 클린 설치 원칙 — 통째 복제하지 않는다

마이그레이션 어시스턴트의 "전체 복사"는 오래된 launchd 정의, 구형 바이너리, 아키텍처가 다른 패키지,
꼬인 권한을 **함께** 옮긴다. 그러면 새 기기에서 같은 문제를 다시 디버깅하게 된다.

| 옮긴다 (선택 이관) | 옮기지 않는다 (새로 설치) |
|---------------------|----------------------------|
| 데이터(SQLite·벡터 인덱스·모델 캐시) | `/Applications` 전체, Homebrew 트리 |
| 설정 파일(`.env`, YAML, plist 원본) | `~/.venv`, `node_modules`, `__pycache__` |
| 키·인증(`~/.ssh`, CLI 인증) | 시스템 라이브러리, 커널 확장 |
| 문서·노트·프로젝트 소스 | 캐시(`~/Library/Caches`), 로그 |
| 셸 설정(`.zshrc`) | 오래된 바이너리(`/usr/local/bin` 에 손으로 넣은 것) |

새 기기: macOS 최신 → `scripts/01_base.sh` → `brew bundle install` → 설정 → **데이터** → `verify.sh` → 서비스 기동.

### 3-2. 데이터 선배치 → 서비스 나중 기동

**launchd 서비스(oMLX, Redis, 에이전트 봇, Wiki 배치)를 켜기 전에** DB·모델 캐시·설정 경로가
제자리에 있어야 한다. 이 순서를 지키는 것이 이 문서 전체에서 가장 중요하다.

```
① 데이터 복사(서비스 꺼진 상태)
② 유저명·경로 정리 (§3-6)
③ 무결성 검사 (sqlite3 / redis-cli)
④ launchctl bootstrap  (또는 brew services start)
⑤ 로그·응답 검증 → ⑥ 원본 기기 롤백 창 유지
```

| 서비스 | 먼저 있어야 하는 것 | 먼저 뜨면 생기는 일 |
|--------|----------------------|----------------------|
| oMLX (`:8000`) | 모델 디렉터리(`--model-dir`), `settings.json` | 빈 모델 목록으로 뜨고, 관리 화면에서 받은 모델이 다른 경로에 쌓인다 |
| Redis | `dump.rdb`, `appendonlydir/`, `redis.conf` | 빈 DB로 시작 → 캐시·큐가 비어 워커가 아무 일도 안 한다 |
| 에이전트 봇(텔레그램·슬랙) | `.env`, 토큰, DB, 작업 디렉터리 | 첫 실행에서 빈 스키마를 만들고, 이후 원본 DB를 복사하면 스키마가 충돌한다 |
| Wiki 배치 | 마크다운 저장소(clone), git 원격·키 | 빈 디렉터리에 새 문서를 쓰기 시작해 원본과 갈라진다 |

원칙: **한 번에 하나씩 켜고, 켠 직후 로그를 본다.** 넷을 동시에 켜면 어느 것이 문제인지 알 수 없다.

### 3-3. SQLite 안전 이관 (라이브 DB는 그대로 rsync 하지 않는다)

`*.db` 만 복사하면 최신 트랜잭션이 `-wal` 에 남아 있어 **데이터가 몇 분~몇 시간 뒤처진다.**
`-wal`/`-shm` 까지 그대로 복사하면 저널 상태가 어긋나 손상될 수 있다.

```bash
# (1) 구형 맥 — 쓰는 프로세스를 먼저 멈춘다(서비스 정지).
#     정지가 불가능하면 .backup 이 트랜잭션 일관성을 맞춰 준다.
sqlite3 /path/to/app.db "PRAGMA wal_checkpoint(TRUNCATE);"
sqlite3 /path/to/app.db ".backup '/tmp/app.db.safe'"

# (2) 전송(-wal/-shm 은 보내지 않는다. checkpoint 로 이미 합쳐졌다)
rsync -avhP --partial /tmp/app.db.safe new-mac:/path/to/app.db

# (3) 새 맥 — 무결성 확인
sqlite3 /path/to/app.db "PRAGMA integrity_check;"     # 기대 출력: ok
sqlite3 /path/to/app.db "PRAGMA journal_mode;"        # 원본과 같은지 확인(wal 권장)

# (4) 행 수 대조(테이블별)
sqlite3 /path/to/app.db "SELECT name FROM sqlite_master WHERE type='table';" \
  | while read -r t; do printf '%-30s %s\n' "$t" "$(sqlite3 /path/to/app.db "SELECT count(*) FROM \"$t\";")"; done
```

- `.backup` 은 **라이브 상태에서도** 일관된 사본을 만든다(백업 API). 다만 이관 시점에는 쓰기를 멈추는 편이 안전하다.
- `-wal` 이 계속 커지면 `wal_checkpoint(TRUNCATE)` 전에 장시간 리더가 있는지 확인한다.
- 벡터 DB(예: sqlite-vec, LanceDB)도 같은 원칙: **서비스 정지 → 스냅샷 → 전송 → 인덱스 재확인**.

### 3-4. Redis 안전 이관

```bash
# (1) 구형 맥 — 현재 상태 확인 후 저장
redis-cli CONFIG GET dir          # 실제 데이터 디렉터리(추측하지 말 것)
redis-cli CONFIG GET appendonly   # no 면 dump.rdb 만, yes 면 appendonlydir 도 필요
redis-cli SAVE                    # "OK" 확인 (BGSAVE 는 비동기)
redis-cli DBSIZE                  # 원본 키 수 기록
brew services stop redis

# (2) 전송 — 데이터 디렉터리 전체를 그대로
#     새 맥 기본 위치: /opt/homebrew/var/db/redis/
rsync -avhP --partial /opt/homebrew/var/db/redis/ new-mac:/opt/homebrew/var/db/redis/
#     redis.conf 를 따로 관리한다면 그것도 함께(경로는 CONFIG GET dir 과 일치시킨다)

# (3) 새 맥 — 복사가 끝난 뒤에만 기동
brew services start redis
redis-cli DBSIZE                  # 원본과 같은 수인지 대조
redis-cli INFO keyspace
```

- 순서를 뒤집어(먼저 시작) 빈 DB로 뜨면, 나중에 파일을 덮어써도 프로세스가 이미 메모리에 빈 상태를 들고 있다. **반드시 정지 상태에서 복사**.
- `appendonly yes` 인데 `appendonlydir/` 를 빠뜨리면 최근 쓰기가 사라진다.
- Redis 를 "캐시"로만 쓰고 데이터가 없어도 된다면 이 단계는 건너뛰고 새로 시작해도 된다 — 그 판단을 먼저 한다.

### 3-5. rsync 안전 규칙

```bash
rsync -avhP --partial \
  --exclude='.venv/' --exclude='node_modules/' --exclude='__pycache__/' \
  --exclude='*.db-wal' --exclude='*.db-shm' \
  --exclude='.DS_Store' --exclude='.git/' \
  ~/Projects/app/ new-mac:~/Projects/app/
```

| 규칙 | 이유 |
|------|------|
| `-avhP` (= `--partial --progress`) | 큰 파일이 끊겨도 이어받는다. 모델 캐시·DB 사본에 필수 |
| **첫 이관에 `--delete` 금지** | 경로를 잘못 잡으면 원본에서 지운다. 2차 검증 후에만, 그것도 `--dry-run` 먼저 |
| `--exclude='*.db-wal' --exclude='*.db-shm'` | DB 는 §3-3 방식으로 따로 옮긴다 |
| `--exclude='.venv/' 'node_modules/' '__pycache__/'` | 새 기기에서 다시 만드는 것이 빠르고 안전하다 |
| `--exclude='.git/'` | 저장소는 clone 이 정답. 통째 복사는 훅·권한·LFS 를 깨뜨린다 |
| 검증은 `rsync -avhn --checksum` | 해시 기준 비교. 크기·시간만 맞는 경우를 걸러낸다 |

- `-a` 는 소유자·권한을 유지하므로, 다른 사용자로 받은 파일은 `sudo chown -R $(whoami) <대상>` 로 정리한다.
- 네트워크 너머 전송은 `new-mac:` 형태로 SSH 경유. 같은 LAN 이면 유선이 압도적으로 빠르다.
- 전송 후: `du -sh <대상>` 와 파일 수(`find <대상> -type f | wc -l`)를 원본과 비교한다.

### 3-6. 유저명·경로 불일치 & Private 에이전트 레포 연동

구형 맥과 신형 맥의 사용자 이름이 다르면 `/Users/<USER>` 경로가 박힌 모든 것이 조용히 실패한다.

```bash
# 하드코딩된 옛 경로 찾기
OLD=/Users/<OLD_USER>
grep -rIl "$OLD" ~/Library/LaunchAgents ~/.config ~/Projects/*/.env ~/Projects/*/config 2>/dev/null
# .env 안의 절대경로
grep -rn "^[A-Z_]*=/Users/" ~/Projects/*/.env 2>/dev/null
```

- `~/Library/LaunchAgents/*.plist` 는 `plutil -p` 로 열어 `ProgramArguments`·`WorkingDirectory`·로그 경로를 전부 확인하고, 옛 경로가 있으면 **다시 렌더링**한다(`sed` 로 고치는 것보다 템플릿 재적용이 안전).
- `.env`·YAML 의 절대경로는 `$HOME` 기준으로 바꿔 두면 다음 이관이 쉬워진다.
- `launchctl print gui/$(id -u)/<label>` 의 `last exit code` 가 78 이면 거의 항상 경로·파일 없음이다.

**에이전트에게 이관을 시키는 워크플로우**

새 맥에서 두 저장소를 **나란히** 클론한다.

```
~/Projects/mac-server-bootstrap/     # 이관 절차·부트스트랩 스크립트(공개)
~/Projects/<AGENT_REPO>/             # 기존 에이전트·자동화 레포(비공개 — 이름은 로컬에서만)
```

에이전트 레포의 `AGENTS.md` 에 한 줄을 넣어 두면 순서를 스스로 지킨다.

```markdown
## 이관 작업 규칙
- 이관은 ~/Projects/mac-server-bootstrap/docs/MIGRATION_CHECKLIST.md 의 §3 순서를 따른다.
- 서비스(launchd)는 데이터 배치·무결성 검사가 끝난 뒤에만 기동한다.
- DB 파일은 rsync 로 직접 복사하지 않고 §3-3 의 .backup 절차를 쓴다.
- 각 단계마다 결과(행 수, DBSIZE, integrity_check)를 보고에 남긴다.
```

비공개 레포 이름·경로·토큰은 **공개 저장소에 적지 않는다.** 위 워크플로우 문서는 로컬 `AGENTS.md` 에만 둔다.

### 3-7. LLM Wiki와 Local DB 분리

| 대상 | 두는 곳 | 백업 |
|------|---------|------|
| Local DB(SQLite·벡터 인덱스) | **내장 NVMe SSD.** 동기화 앱·NAS·네트워크 볼륨 금지 | 단방향 스냅샷(restic / `rsync --link-dest`) |
| LLM Wiki(마크다운 노트) | Git 저장소 | `git push` + 주기적 스냅샷 |
| 모델 캐시 | 내장 SSD(가능하면 외장 NVMe) | 다시 받을 수 있으면 백업 제외 |
| 산출물(리포트·이미지) | 로컬 + 단방향 업로드(rclone) | 주기 복사 |

- **SQLite 를 동기화 폴더나 NAS 에 두면 잠금(locking)이 깨져 DB 가 손상된다.** 네트워크 파일시스템에서는 `-wal` 동작도 보장되지 않는다.
- 위키는 사람이 읽고 diff 를 보는 문서이므로 **Git** 이 맞다. 동기화 앱은 충돌 사본만 만든다([CLOUD_SYNC.md](CLOUD_SYNC.md)).
- 백업은 **단방향**만. 양방향 동기화는 삭제를 전파해 백업의 의미를 없앤다.

```bash
# 단방향 스냅샷 예(로컬 DB) — 외장/NAS 로 밀어 넣기만 한다
rsync -avh --link-dest=/Volumes/backup/db/latest /path/to/db/ /Volumes/backup/db/2026-12-06/
```

---

## 4. Tailscale 노드 전환

같은 노드 이름을 두 기기가 동시에 쓰면 MagicDNS 이름이 충돌한다.

```bash
# 옛 기기: 이름을 바꿔 두거나 로그아웃
sudo tailscale logout          # 또는
tailscale up --hostname old-mac-mini-16

# 새 기기: 옛 이름을 그대로 이어받기
tailscale up --hostname <OLD_NAME> --ssh
```

- [ ] `tailscale status` 에서 새 기기가 옛 이름으로 보임
- [ ] 다른 노드에서 `ssh <OLD_NAME>` 이 새 기기로 붙음
- [ ] Tailscale ACL/공유 설정에 옛 노드가 남아 있지 않음

---

## 5. 48GB 환경 검증 (모델 상주·속도)

이관 직후에는 모델보다 **데이터 무결성**을 먼저 통과시킨다.
`PRAGMA integrity_check` = `ok`, Redis `DBSIZE` 일치, 각 서비스 로그에 새 기기 기동 기록 → 그 다음 모델 검증.

48GB의 목적은 **"16GB에서 못 올리던 모델을 실제로 상주시키고, 그 상태로 에이전트를 돌리는 것"**이다.
숫자를 남겨 두면 나중에 "느려졌다"를 판단할 수 있다.

### 4-1. 권장 배치

| 목적 | 모델 예 | 가중치(4bit) | 비고 |
|------|---------|--------------|------|
| 범용 에이전트 | 27B dense | ~15–17GB | 느리지만 일관적 |
| 빠른 생성 | 35B-A3B (MoE) | ~19–20GB | 활성 파라미터가 적어 tok/s 높음 |
| 임베딩 | bge-m3 / EmbeddingGemma | ~1–2GB | 대형 모델과 동시 상주 가능 |
| OCR·VLM | 4B급 VLM·OCR | ~3GB | 스크린샷·PDF 처리 |

동시에: **대형 1개 + 소형 2개**까지가 현실적 상한. 27B와 35B를 동시에 올리지 않는다.

```bash
# 상한을 명시해 시스템이 죽는 것을 막는다
omlx serve --model-dir ~/Models --memory-guard-gb 34
```

### 4-2. 속도 측정 (같은 조건으로 두 번)

```bash
MODEL="<모델 id>"      # curl -s http://127.0.0.1:8000/v1/models 로 확인
for i in 1 2; do
  curl -s http://127.0.0.1:8000/v1/chat/completions \
    -H 'Content-Type: application/json' \
    -d "{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"Explain tides in 150 words.\"}],\"max_tokens\":200}" \
    -o /tmp/out.$i.json -w "run$i total=%{time_total}s\n"
  python3 -c "import json;d=json.load(open('/tmp/out.$i.json'));print('tokens:',d['usage']['completion_tokens'])"
done
```

첫 실행은 모델 로드·프리필이 섞이므로 **두 번째 실행의 total** 로 tok/s 를 계산한다.

- [ ] 워밍업 후 tok/s 기록 (예: 35B-A3B 4bit → 수십 tok/s, 27B dense → 10~20 tok/s)
- [ ] 8K 프리필 시간 기록
- [ ] 64K 컨텍스트로 1회 실행해 메모리 상한에 걸리지 않는지 확인
- [ ] 활동 모니터 > 메모리 압박이 노랑/빨강으로 가지 않는지 확인
- [ ] `vm_stat` 의 swapouts 가 증가하지 않는지 확인

### 4-3. 16GB에서 하던 일 → 48GB에서 달라지는 것

| 하던 일 | 16GB | 48GB |
|---------|------|------|
| 상주 모델 | 4B~8B 1개 | 27B dense 또는 35B-A3B + 임베딩 |
| 컨텍스트 | 16K~32K | 32K~64K (문서 통째로) |
| 에이전트 파일 탐색 | 컨텍스트 요약으로 길을 잃음 | 대체로 한 세션에 완주 |
| OCR·문서 파싱 | 별도 프로세스로 스왑 | VLM/OCR 동시 상주 |
| 배치 작업 | 한 번에 하나 | 대형 1 + 소형 2 병렬 |

> 48GB라도 "모델 3개를 동시에"는 아니다. Metal 이 쓸 수 있는 상한은 통합 메모리의 약 70~75%다.

---

## 6. 롤백 창

옛 16GB 기기는 **최소 2주** 지우지 않는다.

- [ ] 옛 기기 전원은 끄지 말고 잠자기만(원격 복귀용)
- [ ] 옛 기기의 Tailscale 노드는 유지(이름만 바꿔 둠)
- [ ] git 원격이 없는 프로젝트는 옛 기기에 원본이 남아 있는지 확인
- [ ] 새 기기에서 자동화가 2주 무사고면 옛 기기 정리

---

## 7. 흔한 실패 7가지

1. **계정 이름이 달라 launchd 가 전부 실패** — plist 안의 `/Users/<이름>` 을 치환했는지 확인. `launchctl print` 의 `last exit code` 가 78이면 경로 문제다.
2. **FileVault 를 켜 둔 채 원격 재부팅** — 재부팅 후 SSH·Tailscale 이 안 뜬다. 콘솔 접근이 필요하다. 계획된 재부팅은 `sudo fdesetup authrestart`.
3. **모델 캐시 권한/소유자 불일치** — `rsync -a` 로 옮기면 소유자가 남는다. `sudo chown -R $(whoami) ~/.cache/huggingface` 로 정리.
4. **`launchctl bootstrap` 이 `Input/output error`** — SSH 세션에 GUI 로그인 세션이 없을 때 난다. 콘솔 로그인 후 다시 하거나, 임시로 `nohup` 으로 띄운다.
5. **Tailscale 노드 이름 충돌** — 두 기기가 같은 이름이면 MagicDNS 가 오락가락한다. 옛 노드 이름을 먼저 바꾼다.
6. **`brew bundle` 이 cask 에서 멈춤** — GUI 앱은 최초 실행 시 보안 승인이 필요하다. `brew bundle install` 을 다시 돌리면 이어서 진행된다.
7. **데이터보다 서비스가 먼저 떠서 빈 DB가 생겼다** — launchd 가 먼저 올라오면 SQLite 는 파일과 스키마를 새로 만들고, Redis 는 빈 DB로 시작한다. 그 뒤 원본을 덮어쓰면 `-wal` 불일치·"no such table" 오류가 난다. 조치: 서비스 전체 정지 → 잘못 생성된 새 DB 삭제 → §3-3 절차로 원본 이관 → 검사 → 기동.
