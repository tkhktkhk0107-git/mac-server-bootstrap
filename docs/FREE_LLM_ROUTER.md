# 무료 LLM 라우터 (llm-free)

여러 제공자의 **무료 tier** 를 하나의 OpenAI 호환 엔드포인트로 묶는다.

```
OpenCode / Hermes / 스크립트
        │  base_url = http://127.0.0.1:4000/v1 , model = llm-free
        ▼
   LiteLLM Proxy (Router)
        ├─ Gemini Flash   (무료 한도)
        ├─ Groq           (무료 한도)
        ├─ Cerebras       (무료 한도)
        ├─ OpenRouter :free 모델
        └─ Mistral        (무료 한도)
```

한 곳이 429(한도 초과)나 5xx 를 내면 다음 후보로 넘어가고, 연속 실패한 제공자는
`cooldown_time` 동안 후보에서 빠진다. 앱 입장에서는 **모델 하나**만 보인다.

---

## 설치

```bash
bash scripts/03_ai_free_router.sh                 # 설치 + 설정 + 즉시 기동
bash scripts/03_ai_free_router.sh --with-launchd  # 로그인 시 자동 기동
bash scripts/03_ai_free_router.sh --config-only   # 설정 파일만 배치
```

배치되는 것:

| 경로 | 내용 |
|------|------|
| `~/ai/litellm/config.yaml` | 라우터 설정(제공자·전략·쿨다운) |
| `~/ai/litellm/env.free-llm` | API 키 (600, 커밋 금지) |
| `~/ai/litellm/run.sh` | 키 파일을 읽어 litellm 을 exec 하는 래퍼 (700) |
| `~/Library/LaunchAgents/com.local.litellm-free.plist` | `--with-launchd` 일 때만 |

> 키를 plist 에 넣지 않는 이유: launchd 정의는 평문이고 백업·스크린샷에 잘 노출된다.
> 래퍼가 `env.free-llm` 을 source 한 뒤 프로세스를 교체(`exec`)하면 키는 메모리에만 있다.

---

## 확인

```bash
# 살아 있나
curl -s http://127.0.0.1:4000/health/liveliness

# 어떤 모델이 보이나(별칭 기준)
curl -s http://127.0.0.1:4000/v1/models | python3 -m json.tool | head -30

# 한 번 호출
curl -s http://127.0.0.1:4000/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"llm-free","messages":[{"role":"user","content":"한 문장으로 자기소개 해줘"}]}' \
  | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['choices'][0]['message']['content'])"

# 어느 제공자가 응답했는지 보고 싶으면 헤더를 켠다(config.yaml litellm_settings)
#   return_response_headers: true
```

로그: `~/Library/Logs/litellm-free.out.log` / `.err.log`

---

## 설정 읽는 법 (`config.yaml`)

| 키 | 의미 | 무료 tier 실전값 |
|----|------|------------------|
| `model_name` | 앱이 부르는 별칭. 같으면 같은 그룹 | `llm-free` |
| `routing_strategy` | 고르는 방식 | `simple-shuffle`(기본), `least-busy`(동시 요청 많을 때) |
| `num_retries` | 다른 제공자로 재시도 | 2 |
| `allowed_fails` | 몇 번 연속 실패하면 잠시 제외 | 2 |
| `cooldown_time` | 제외 시간(초) | 60 (429 잦으면 120~300) |
| `timeout` | 요청 제한(초) | 120 (무료 tier 는 큐 대기가 있음) |
| `drop_params` | 모르는 파라미터 무시 | `true` |

제공자를 추가하려면 `model_name: llm-free` 항목을 하나 더 넣으면 된다.
모델 id 는 반드시 그 제공자 콘솔/문서에서 **지금 유효한 값**으로 확인한다(자주 바뀐다).

---

## 무료 tier 의 실제 제약 (숨기지 않고 적는다)

1. **분당·일당 한도**가 있다. 에이전트 루프는 한 번에 수십 번 호출하므로 금방 소진된다.
   → 잔일(제목 생성·요약·분류)에만 쓰고, 핵심 추론은 로컬 모델이나 유료 API 로 둔다.
2. **입력이 학습·로깅에 쓰일 수 있다.** 무료 tier 의 대가는 대개 데이터다.
   → 비밀키, 고객 정보, 사내 문서, 개인 식별 정보를 넣지 않는다.
3. **모델이 조용히 바뀐다.** 제공자가 무료 모델을 내리면 404 가 난다.
   → 실패하면 `config.yaml` 의 해당 항목을 잠시 주석 처리한다.
4. **도구 호출(function calling) 품질이 제각각**이다. 에이전트 루프에서는 `llm-free-tools` 처럼 후보를 좁힌다.
5. **지연이 들쭉날쭉**하다. 대화형에는 답답할 수 있다. 배치·야간 작업에 적합하다.
6. **약관**은 제공자마다 다르다. 자동화 트래픽을 금지하는 곳도 있으니, 업무에 쓸 때는 각 약관을 확인한다.

---

## 어디에 붙이나

### 계층을 지켜서 붙인다

| 계층 | 무엇 | `llm-free` 연결 |
|------|------|------------------|
| L1 | 판단·설계(사람 + 메인 어시스턴트) | ❌ 클라우드 유지 |
| L2 | 로컬 추론(oMLX 27B/35B) | — 별개 계층 |
| L3 | **Claude Code / Codex CLI** | ❌ **붙이지 않는다** |
| L4 | **OpenCode / Hermes / 배치 워커** | ✅ 여기가 목적지 |

L3 에 붙이지 않는 이유: 무료 한도가 에이전트 루프에서 분 단위로 소진되고, 제공자마다
도구 호출(function calling) 형식이 조금씩 달라 긴 코딩 세션이 중간에 깨진다.
코딩 CLI 는 구독/API 로 직접 쓰고, **그 결과물을 요약·분류·번역하는 잔일만** 이 라우터로 보낸다.

### OpenCode

`~/.config/opencode/opencode.json` 에 커스텀 프로바이더로 등록한다
(`templates/opencode.local.json.example` 참고).

```json
"llm-free": {
  "npm": "@ai-sdk/openai-compatible",
  "options": { "baseURL": "http://127.0.0.1:4000/v1", "apiKey": "sk-local-placeholder" },
  "models": { "llm-free": { "name": "llm-free" } }
}
```

잔일용으로 `"small_model": "llm-free/llm-free"` 를 두면 로컬 GPU 를 아낀다.

### Hermes

`hermes model` 에서 OpenAI 호환 엔드포인트로 `http://127.0.0.1:4000/v1`, 모델 `llm-free` 를 지정한다.

### 일반 스크립트(OpenAI SDK)

```python
from openai import OpenAI
client = OpenAI(base_url="http://127.0.0.1:4000/v1", api_key="sk-local-placeholder")
r = client.chat.completions.create(model="llm-free",
                                   messages=[{"role": "user", "content": "ping"}])
print(r.choices[0].message.content)
```

### 로컬 모델과의 조합(권장 패턴)

| 역할 | 담당 | 이유 |
|------|------|------|
| 판단·긴 문맥·코드 작성 | 로컬 27B/35B (oMLX) 또는 코딩 CLI 직접 | 데이터가 밖으로 안 나감, 일관적 |
| 잔일·대량 분류·야간 배치 | `llm-free` | 전기·시간 절약, 실패해도 손실 적음 |
| 로컬 서버 다운 시 임시 대체 | `llm-free` | "완전 정지"를 막는 안전망 |
| 무료 tier 전멸(429) 시 최종 폴백 | 로컬 oMLX | 배치가 멈추지 않게 (아래) |

### 무료 tier 전멸 시 로컬로 최종 폴백

무료 API 는 한도 소진이 일상이다. 그것으로 야간 배치가 통째로 죽지 않게,
Router 의 **마지막 후보**를 로컬 oMLX 로 둘 수 있다.

`config.yaml` 의 `model_list` 에 아래를 추가하고(주석 해제),

```yaml
  - model_name: llm-free-final
    litellm_params:
      model: openai/<LOCAL_MODEL_ID>
      api_base: http://127.0.0.1:8080/v1      # 실제 omlx serve --port 값
      api_key: sk-local-placeholder
      timeout: 600
    model_info:
      provider: omlx
      tier: local
```

`router_settings.fallbacks` 에 한 줄을 더한다.

```yaml
  fallbacks:
    - llm-free-tools: ["llm-free"]
    - llm-free: ["llm-free-final"]
```

- **포트 주의**: oMLX 기본 포트는 `8000` 이고, `--port 8080` 으로 띄웠다면 8080 이다.
  8080 을 쓰는 구성이면 위 예시 그대로, 기본값이면 `8000` 으로 바꾼다.
  확인: `curl -s http://127.0.0.1:8000/v1/models` (또는 8080)
- `<LOCAL_MODEL_ID>` 는 `/v1/models` 가 돌려주는 **실제 id** 를 쓴다.
- `timeout` 을 크게 두는 이유: dense 모델은 prefill 이 길다.
- 로컬이 꺼져 있으면 폴백도 실패한다 — 그게 정상이다(무료가 살아 있으면 도달하지 않는다).
- 반대 방향(로컬 다운 → 무료)은 `templates/opencode.local.json.example` 의 `small_model` 이나
  앱 쪽 폴백 설정으로 처리한다.

---

## 운영 팁

- `--host 127.0.0.1` 유지. LAN 에 열어야 하면 `LITELLM_MASTER_KEY` 를 반드시 설정한다.
- 부팅 후 자동 기동: `--with-launchd`, 또는 임시로 `nohup ~/ai/litellm/run.sh &`.
- 상태 확인은 `scripts/verify.sh` 가 `:4000` 헬스체크로 처리한다(미사용이면 `[SKIP (optional)]`).
- 설정을 바꾼 뒤: `launchctl kickstart -k gui/$(id -u)/com.local.litellm-free`
