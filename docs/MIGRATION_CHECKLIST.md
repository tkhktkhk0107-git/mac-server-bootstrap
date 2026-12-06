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

순서를 바꾸면 나중에 다시 해야 한다. 특히 **Homebrew → 도구 → 설정 → 모델** 순서를 지킨다.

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

## 3. Tailscale 노드 전환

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

## 4. 48GB 환경 검증 (모델 상주·속도)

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

## 5. 롤백 창

옛 16GB 기기는 **최소 2주** 지우지 않는다.

- [ ] 옛 기기 전원은 끄지 말고 잠자기만(원격 복귀용)
- [ ] 옛 기기의 Tailscale 노드는 유지(이름만 바꿔 둠)
- [ ] git 원격이 없는 프로젝트는 옛 기기에 원본이 남아 있는지 확인
- [ ] 새 기기에서 자동화가 2주 무사고면 옛 기기 정리

---

## 6. 흔한 실패 6가지

1. **계정 이름이 달라 launchd 가 전부 실패** — plist 안의 `/Users/<이름>` 을 치환했는지 확인. `launchctl print` 의 `last exit code` 가 78이면 경로 문제다.
2. **FileVault 를 켜 둔 채 원격 재부팅** — 재부팅 후 SSH·Tailscale 이 안 뜬다. 콘솔 접근이 필요하다. 계획된 재부팅은 `sudo fdesetup authrestart`.
3. **모델 캐시 권한/소유자 불일치** — `rsync -a` 로 옮기면 소유자가 남는다. `sudo chown -R $(whoami) ~/.cache/huggingface` 로 정리.
4. **`launchctl bootstrap` 이 `Input/output error`** — SSH 세션에 GUI 로그인 세션이 없을 때 난다. 콘솔 로그인 후 다시 하거나, 임시로 `nohup` 으로 띄운다.
5. **Tailscale 노드 이름 충돌** — 두 기기가 같은 이름이면 MagicDNS 가 오락가락한다. 옛 노드 이름을 먼저 바꾼다.
6. **`brew bundle` 이 cask 에서 멈춤** — GUI 앱은 최초 실행 시 보안 승인이 필요하다. `brew bundle install` 을 다시 돌리면 이어서 진행된다.
