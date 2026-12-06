# 트러블슈팅

실제로 부딪힌 순서대로 적었다. 증상 → 원인 → 조치 순.

---

## 1. 재부팅 후 원격에서 안 들어가진다

**증상** 몇 분이 지나도 SSH·Tailscale 이 응답하지 않는다. 콘솔에 가 보면 로그인 화면이다.

**원인** FileVault 가 켜져 있으면 부팅 직후 디스크 암호를 풀어야 하고, 그 전에는
네트워크 스택과 로그인 항목이 뜨지 않는다.

**조치**

```bash
fdesetup status                       # "FileVault is On." 확인
sudo fdesetup authrestart             # 계획된 재부팅: 1회성으로 암호를 미리 받고 자동 해제 후 재시동
```

- 당장 콘솔에 갈 수 없다면 기다려도 해결되지 않는다. 물리 접근이 필요하다.
- 재부팅을 자주 해야 하는 서버라면 FileVault 를 끄거나, 재부팅을 스케줄에 넣지 않는다.

---

## 2. `pmset autorestart 1` 이 먹지 않는다

**증상** 명령은 성공한 것처럼 보이는데 `pmset -g custom` 에 값이 없거나 다시 0.

**원인** Apple Silicon 일부 모델·macOS 버전에서 `autorestart` 를 CLI 로 받지 않는다.
MDM(회사/학교 관리 Mac)이 프로파일로 되돌리는 경우도 있다.

**조치** 시스템 설정 > 에너지(배터리) > **정전 후 자동으로 시동** 을 직접 켠다.
`scripts/02_power_server.sh` 는 이 경우 WARN 만 내고 계속 진행한다.

---

## 3. oMLX: `projected memory ... would exceed the memory ceiling`

**증상**

```
projected memory 51.67GB would exceed the memory ceiling 37.44GB
(current: 32.59GB, model: 19.08GB)
```

**원인** 모델 가중치 + 이미 쓰고 있는 메모리(앱·Docker·다른 모델)가 상한을 넘는다.

**조치**

```bash
# 1) 무엇이 메모리를 잡고 있나
ps -Ao pid,rss,comm | sort -k2 -nr | head -10
# 2) Docker Desktop 은 통째로 VM 메모리를 잡는다 — 안 쓰면 종료
osascript -e 'quit app "Docker"'
# 3) 상한을 명시해 띄운다
omlx serve --model-dir ~/Models --memory-guard-gb 34
```

48GB 기기에서도 **대형 모델 2개 동시 상주는 실패**한다. 하나만 올린다.

---

## 4. oMLX 모델 목록이 비어 있다 (`Available models: (none)`)

**증상** 앱을 열었더니 모델이 하나도 안 보인다. 그런데 HF 캐시에는 모델이 있다.

**원인** 앱을 그냥 열면 `model_dir` 설정이 빠져 기본 경로(`~/.omlx/models`)를 본다.
모델이 다른 디렉터리에 있으면 안 보인다.

**조치**

```bash
cat ~/.omlx/settings.json | python3 -m json.tool | head -20   # model_dir 확인
omlx start                                                    # 설정대로 기동
# 또는 명시적으로
omlx serve --model-dir "$HOME/Models"
curl -s http://127.0.0.1:8000/v1/models | head
```

`omlx serve --model-dir ...` 를 한 번 실행하면 그 경로가 `settings.json` 에 저장된다.

---

## 5. `launchctl bootstrap` 이 `Input/output error`

**증상**

```
Bootstrap failed: 5: Input/output error
```

**원인** GUI 로그인 세션이 없는 상태(SSH 만 붙은 상태)에서 `gui/$(id -u)` 도메인에 넣으려 할 때.
또는 같은 라벨이 이미 로드되어 있을 때.

**조치**

```bash
launchctl bootout gui/$(id -u)/<label> 2>/dev/null
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/<label>.plist
launchctl print gui/$(id -u)/<label> | head -20
```

- 콘솔에서 한 번 로그인한 뒤 다시 시도한다.
- 급하면 임시로: `nohup <명령> >~/Library/Logs/<label>.log 2>&1 &`
- 재부팅 후에도 살아 있어야 하면 결국 launchd 등록이 필요하다.

---

## 6. 8000 포트가 이미 사용 중

**증상** `address already in use`

**원인** `brew services start omlx` 로 띄운 것과 직접 만든 launchd(`com.local.omlx`)가
동시에 같은 포트를 잡으려 한다. **감독자는 하나만** 둔다.

```bash
lsof -nP -iTCP:8000 -sTCP:LISTEN
brew services list | grep omlx
launchctl list | grep -i omlx
# 하나를 고른다
brew services stop omlx                      # 또는
launchctl bootout gui/$(id -u)/com.local.omlx
```

---

## 7. 로컬 에이전트가 없는 파일을 찾아 헤맨다

**증상** 27B급 로컬 모델이 컨텍스트 요약(compaction) 후 존재하지 않는 파일명을 만들어 내고,
엉뚱한 파일을 읽는다.

**원인** 작은 모델은 저장소 지도를 스스로 만들지 못한다. 파일 목록을 프롬프트에 넣어 줘야 한다.

**조치** 프로젝트 루트에 `AGENTS.md` 를 둔다(`templates/AGENTS.md.example`).

- 첫 절에 **탐색 규칙**을 넣는다: `rg --files | head -100` 로 먼저 목록을 만들 것,
  문서에 없는 파일명을 만들어 내지 말 것.
- 디렉터리 지도 표를 10줄 이내로 유지한다.
- 200줄을 넘기면 다 읽지 않는다.

---

## 8. `claude: command not found` / `codex: command not found`

**원인** 설치 경로가 PATH 에 없다.

```bash
# Claude Code 네이티브 설치
ls ~/.local/bin/claude
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc && source ~/.zshrc

# Homebrew cask 로 설치한 경우
brew --prefix        # /opt/homebrew
eval "$(/opt/homebrew/bin/brew shellenv)"
```

새 터미널을 열어야 반영되는 경우가 많다. `which -a claude` 로 중복 설치도 확인한다.

---

## 9. Codex 가 구독이 아니라 API 로 과금된다

**증상** ChatGPT 구독을 쓰고 있는데 청구서에 API 사용료가 찍힌다.

**원인** 셸에 `OPENAI_API_KEY` 가 export 되어 있으면 `codex` 가 그 키를 우선한다.

```bash
echo "OPENAI_API_KEY=${OPENAI_API_KEY:-<없음>}"
codex login status        # 실제 인증 방식 확인
unset OPENAI_API_KEY      # 필요할 때만
```

**조치** 구독으로 쓰려면 키를 셸 프로필에서 빼고 `codex login`. CI·자동화는 반대로 키를 쓴다.

---

## 10. 헤드리스(원격)에서 로그인 창이 안 뜬다

| CLI | 조치 |
|-----|------|
| Claude Code | `claude setup-token` 으로 장기 토큰 발급 → `export CLAUDE_CODE_OAUTH_TOKEN=...` |
| Codex | `codex login --device-auth` (ChatGPT 보안 설정에서 기기 코드 로그인 허용 필요) |
| Codex(대안) | 로컬에서 `ssh -L 1455:localhost:1455 <user>@<host>` 후 `codex login` |

---

## 11. litellm 라우터가 401 / 키를 못 찾는다

**증상** `AuthenticationError` 또는 `api_key` 가 비었다는 오류.

**원인** `config.yaml` 의 `os.environ/GEMINI_API_KEY` 는 **프로세스 환경변수**를 읽는다.
launchd 는 `.env` 파일을 읽지 않는다.

**조치** `~/ai/litellm/run.sh` 로 띄웠는지 확인한다(이 래퍼가 키 파일을 source 한다).

```bash
grep -c REPLACE_ME ~/ai/litellm/env.free-llm     # 0 이어야 정상
~/ai/litellm/run.sh                              # 직접 실행해 오류를 본다
launchctl kickstart -k gui/$(id -u)/com.local.litellm-free
```

---

## 12. 무료 라우터가 계속 429 를 낸다

**원인** 무료 tier 는 분당/일당 한도가 있고, 에이전트 루프는 금방 소진한다.

**조치**

- `config.yaml` 에서 `cooldown_time: 180` 정도로 늘린다.
- 잔일 전용으로만 쓰고 핵심 추론은 로컬 모델로 돌린다.
- 제공자를 하나 더 추가한다(`model_name: llm-free` 항목 복제).
- 야간 배치 시간을 제공자별로 나눈다.

---

## 13. Tailscale 이 재부팅 후 안 올라온다

**원인별 조치**

```bash
# 상태
tailscale status
sudo launchctl list | grep -i tailscale

# Homebrew formula(standalone daemon) 로 설치한 경우
sudo tailscaled install-system-daemon
sudo launchctl kickstart -k system/com.tailscale.tailscaled

# 메뉴바 앱(cask)으로 설치한 경우: 시스템 설정 > 일반 > 로그인 항목 에서
#  Tailscale 이 사용 중지되지 않았는지 확인
```

둘 다 설치되어 있으면 충돌한다. 하나만 남긴다.

---

## 14. `brew bundle` 이 중간에 멈춘다

cask(GUI 앱)는 최초 실행·보안 승인이 필요해 자동 설치가 멈출 수 있다.

```bash
brew bundle install --file ~/migration-snapshot/Brewfile   # 다시 실행하면 이어서 진행
brew bundle check  --file ~/migration-snapshot/Brewfile    # 남은 것 확인
```

---

## 15. 검증 없이 재부팅했다가 돌아오지 못했다

앞으로는:

```bash
bash scripts/verify.sh          # FAIL 0, WARN 확인
sudo fdesetup authrestart       # FileVault 켜져 있을 때
```

`verify.sh` 의 FileVault 항목이 WARN 이면 **재부팅은 물리 접근이 가능할 때만** 한다.
