# 미션 B4-2 — 컴퓨터가 갑자기 느려지거나 멈췄을 때 원인 찾아 고치기

장애 세 가지(메모리 누수/OOM, CPU 과점유, 교착상태)를 리눅스 컨테이너에서 실제로 재현하고,
관제 로그와 시스템 도구 출력을 증거로 모아 GitHub Issue 형식 리포트로 정리한 것입니다.

제출물의 본체는 **코드가 아니라 리포트 3건**입니다.

| 리포트 | 장애 | 제공 바이너리 측정값 Before → After |
|---|---|---|
| [`reports/01_OOM.md`](reports/01_OOM.md) | Memory Leak → MemoryGuard(SIGKILL) | **21초 → 123초 생존** (`MEMORY_LIMIT` 128→512) |
| [`reports/02_CPU.md`](reports/02_CPU.md) | CPU 과점유 → CpuWorker(SIGTERM) | **37초 → 49초 생존** (`CPU_MAX_OCCUPY` **100→10**) |
| [`reports/03_DEADLOCK.md`](reports/03_DEADLOCK.md) | 교착상태 → 무응답 (프로세스는 살아 있음) | **영구 정지 → 정상 동작** (`MULTI_THREAD_ENABLE` true→false) |
| [`reports/04_BONUS_SCHEDULING.md`](reports/04_BONUS_SCHEDULING.md) | (보너스) 로그 패턴으로 스케줄링 알고리즘 추론 | — |

위 수치는 **제공 바이너리** 로 돌린 것입니다 (`evidence/`, 아래 절).
리포트 **본문**은 제공 바이너리를 받기 전 대체 앱으로 쓴 것이라 수치와 조치 방향이 다릅니다.
각 리포트 맨 위에 그 사실을 적어 뒀습니다.

---

## 제공 바이너리로 재실행한 결과 (2026-11-29 추가)

처음에는 `agent-app-leak.zip` 을 받지 못해 대체 앱으로 했습니다. 뒤늦게 zip 을 받아서
**제공 바이너리로 전부 다시 돌렸습니다.** `evidence/` 안의 증거는 모두 제공 바이너리 실행 결과입니다.

```bash
unzip agent-app-leak.zip -d /tmp/agentzip
mkdir -p vendor && cp /tmp/agentzip/agent-leak-app-* vendor/ && chmod +x vendor/agent-leak-app-*
bash docker/run.sh
# 컨테이너 안에서
MEMORY_LIMIT=128 CPU_MAX_OCCUPY=10 MULTI_THREAD_ENABLE=false bash bin/scenario.sh oom_before
```

바이너리는 과정 배포물이라 저장소에 올리지 않았습니다 (`.gitignore`).

### 여섯 번의 실행 결과

| 라벨 | MEMORY_LIMIT | CPU_MAX_OCCUPY | MULTI_THREAD | 결과 | 종료 코드 |
|---|---|---|---|---|---|
| `oom_before` | **128** | 10 | false | **21초에 MemoryGuard 강제 종료** (RSS 16.3→141.3MB) | 137 (SIGKILL) |
| `oom_after` | **512** | 10 | false | 123초 생존 (RSS 416.6MB 까지, 임계치 미도달) | 종료 안 됨 |
| `cpu_before` | 512 | **100** | false | **37초에 CpuWorker 강제 종료** (RSS 16.3MB 고정) | 143 (SIGTERM) |
| `cpu_after` | 512 | **10** | false | 49초 생존 | 종료 안 됨 |
| `dl_before` | 512 | 10 | **true** | **영구 정지** (65초 생존, RSS 16.3→16.4MB, CPU 0.0%) | 종료 안 됨 |
| `dl_after` | 512 | 10 | **false** | 49초 정상 동작 | 종료 안 됨 |

### 대체 앱과 달랐던 점

**1. `CPU_MAX_OCCUPY` 의 방향이 반대입니다.**

제 대체 앱은 임계치를 올리면 더 오래 살았습니다. 제공 바이너리는 **반대**입니다.
`CpuWorker` 가 `CPU_MAX_OCCUPY` 를 *목표치* 로 삼아 부하를 끌어올립니다.

```
CPU_MAX_OCCUPY=10   → 5% ↔ 10% 사이를 오르내리며 (Peak reached / Cooldown complete) 안전하게 생존
CPU_MAX_OCCUPY=100  → 5% → 14% → 27% → 41% → 51% → 57% 로 계속 상승
                      [CRITICAL] [CpuWorker] CPU Threshold Violated! (57.37%)  → SIGTERM
```

`CPU_MAX_OCCUPY=100` 일 때 Resource Check 가 `[ WARNING: Recommend Under 50% ]` 를 찍습니다.
즉 **값을 올리는 것이 보호가 아니라 위험을 키우는 설정**입니다. 조치 방향이 반대입니다.

**2. 프로세스가 둘입니다. 감시 대상을 잘못 고르면 증거가 통째로 틀어집니다.**

PyInstaller 로 묶인 바이너리라 부트로더(부모)가 실제 워커(자식)를 띄웁니다.
셸이 받는 PID 는 **부모**입니다.

```
agent-a+  20   1  /work/vendor/agent-leak-app-arm64     <- 부트로더, VmRSS 1548 kB,  스레드 1개, WCHAN do_wait
agent-a+  24  20  /work/vendor/agent-leak-app-arm64     <- 실제 워커, VmRSS 16676 kB, 스레드 3개
```

부모를 감시하면 RSS 가 1.5MB 에 고정되고 CPU 가 0% 입니다. **메모리 누수도 CPU 과점유도
하나도 안 보입니다.** 그래서 `monitor.sh` 의 `find_app_pid()` 를
"같은 이름 후보 중 자손이 없는 것(= 잎)을 고른다" 로 고쳤습니다.

제대로 골랐는지는 앱이 스스로 알려 줍니다.

```
[CRITICAL] [MemoryGuard] Self-terminating process 24 to prevent system instability.
```

앱이 찍은 `24` 와 `monitor.sh` 가 고른 PID 가 같습니다.

**3. 데드락 로그에 자원 이름이 나옵니다.** 대체 앱은 `LOCK_A` / `LOCK_B` 였는데 제공 앱은 이렇습니다.

```
[Worker-Thread-1] LOCK ACQUIRED: [Shared_Memory_A]. (Holding...)
[Worker-Thread-2] LOCK ACQUIRED: [Socket_Pool_B]. (Holding...)
[Worker-Thread-1] Need resource [Socket_Pool_B] to finish job.
[Worker-Thread-1] WAITING for [Socket_Pool_B]... (Status: BLOCKED)
[Worker-Thread-2] Need resource [Shared_Memory_A] to write logs.
[Worker-Thread-2] WAITING for [Shared_Memory_A]... (Status: BLOCKED)
```

순환 대기가 그대로 보입니다.

```
   Thread-1 ── 쥐고 있음 ──> Shared_Memory_A <── 기다림 ── Thread-2
       │                                                    ▲
       └── 기다림 ──> Socket_Pool_B ── 쥐고 있음 ───────────┘
```

그리고 `ps -L` 이 세 스레드 전부 `futex_wait_queue` 로 보여 줍니다. 커널이 "락을 기다린다" 고
직접 알려 주는 것입니다. `STAT` 의 `N` 은 로그의
`[SafetyGuard] Process priority lowered (nice=10)` 과 맞습니다.

```
    PID     TID STAT %CPU %MEM WCHAN                  COMMAND
     24      24 SNl   0.0  0.4 futex_wait_queue       agent-leak-app-
     24      83 SNl   0.0  0.4 futex_wait_queue       agent-leak-app-
     24      84 SNl   0.0  0.4 futex_wait_queue       agent-leak-app-
```

**4. Boot Sequence 가 6단계입니다.** 대체 앱은 8단계로 만들었습니다. 검사 항목은 같고 묶음이 다릅니다.

### 리포트 본문은 아직 대체 앱 기준입니다

`reports/` 의 네 리포트는 **대체 앱으로 돌린 증거를 가지고 쓴 것**입니다.
위에서 본 것처럼 제공 바이너리와 다른 점이 있습니다 (특히 `CPU_MAX_OCCUPY` 방향).

제공 바이너리 기준으로 다시 쓰지 않았습니다. 그 작업을 하려면 세 리포트의
증거·수치·조치 방향을 전부 교체해야 하는데, 지금 필요한 범위를 넘습니다.
**제공 바이너리의 실제 측정값은 이 절의 표와 `evidence/` 가 전부 담고 있습니다.**

---

## 처음에 제공 바이너리 없이 했던 이야기

과제 PDF 는 `agent-app-leak.zip` (x86 / arm64 바이너리) 를 받아 실행하라고 합니다.
**그 파일을 받지 못했습니다.** 그래서 `app/agent_leak_app.py` 를 대체품으로 직접 만들었습니다.

PDF 에 적힌 조건을 그대로 맞췄습니다.

- 4-1. 사전 준비 사항 표의 환경변수 / 키파일 / 포트 / 권한 조건 전부 (Boot Sequence 8단계)
- 3. 케이스별 필수 증거 최소 요건에 나오는 로그 문구
  (`Memory limit exceeded...`, `SELF-TERMINATED...`, `WATCHDOG... SIGTERM`, `WAITING... BLOCKED`)
- 8. 결과 예시의 MemoryGuard / Watchdog 로그 모양

제공 바이너리와 다를 수 있는 점도 적어 둡니다.

1. **장애 종류를 `AGENT_FAULT_MODE` 로 고릅니다.** (`leak` / `cpu` / `deadlock` / `normal`)
   제공 바이너리는 아마 세 장애가 같은 실행 안에서 조건에 따라 터질 것입니다.
   여기서는 케이스를 하나씩 떼어 관측해야 해서 모드를 명시적으로 나눴습니다.
2. **재현 시간을 줄이려고 속도 조절 변수를 뒀습니다.** PDF 예시는 10분 뒤 종료인데,
   `AGENT_LEAK_CHUNK_MB=8`, `AGENT_LEAK_INTERVAL=1` 로 15초 안에 같은 일이 일어나게 했습니다.
   장애의 **모양**(선형 상승, 임계치 도달, 자기 종료)은 같고 **시간 축만** 압축했습니다.
3. 메모리/CPU 수치를 `/proc/self` 에서 직접 읽습니다. 리눅스 전용입니다.

제공 바이너리를 받으면 `app/agent_leak_app.py` 를 지우고 그것으로 바꾸면 됩니다.
`monitor.sh` 는 `AGENT_APP_NAME` 환경변수로 감시 대상 이름을 바꿀 수 있습니다.

---

## 폴더 구조

```
app/agent_leak_app.py   장애를 재현하는 앱 (대체 구현)
bin/monitor.sh          관제 스크립트. B4-1 것에 프로세스별 열 3개를 더했다
bin/scenario.sh         시나리오 하나를 돌리고 증거를 모으는 스크립트
docker/                 Ubuntu 22.04 실습 환경
reports/                장애 분석 리포트 3건 + 보너스 1건   <- 제출물의 본체
evidence/               위 리포트가 인용하는 원본 로그. 전부 실제 실행 결과다
docs/요구사항_수행_내역서.md
```

`evidence/` 안의 파일은 전부 **실제로 돌려서 나온 것**입니다. 손으로 쓴 수치는 없습니다.

```
evidence/<모드>_<라벨>/
  env.txt                   그 실행의 환경변수 전체
  app.log                   앱 실행 로그 (Boot Sequence ~ 종료)
  monitor.log               monitor.sh 관제 로그 (한 줄 = 한 샘플)
  monitor_sample_NN.txt     각 샘플의 monitor.sh 전체 출력
  cpu_top.txt               (cpu 모드) top -b -n2 / ps 출력
  threads.txt               (deadlock 모드) ps -L 스레드별 상태
  result.txt                생존 시간 / 종료 코드 / 마지막 생존 여부
```

---

## 평가/시연용 한 방 스크립트

맥에서 그냥 이거 하나 돌리면 됩니다. colima 가 꺼져 있으면 켜고, 이미지도 빌드합니다.

```bash
bash demo.sh          # 장애 3종 한 바퀴 (약 2분)
bash demo.sh oom      # 하나만
bash demo.sh cpu
bash demo.sh dl
```

**미리 해둘 것** — 과정에서 받은 `agent-app-leak.zip` 을 `vendor/` 에 넣어야 합니다.
바이너리는 저장소에 없습니다 (`.gitignore`).

```bash
unzip ~/Desktop/agent-app-leak.zip -d /tmp/agentzip
mkdir -p vendor && cp /tmp/agentzip/agent-leak-app-* vendor/
chmod +x vendor/agent-leak-app-*
```

없으면 `demo.sh` 가 이 명령들을 알려주고 멈춥니다.

## 돌려 보는 방법

리눅스가 필요합니다. macOS 에는 `/proc` 이 없고 `free`, `ps -L`, `top -H` 가 다릅니다.
과제 PDF 6번도 컨테이너 사용을 권장합니다.

### 1) 환경 준비

맥에서 Docker Desktop 대신 colima 를 썼습니다. CLI 로만 되고 가볍습니다.

```bash
brew install colima docker
colima start --cpu 2 --memory 4
```

### 2) 이미지 빌드하고 들어가기

```bash
bash docker/run.sh
```

`agent-admin` 계정(uid 1000)으로 `/work` 에 들어갑니다.
**root 로는 앱이 뜨지 않습니다.** Boot Sequence 1단계가 root 를 거부합니다.

### 3) 시나리오 하나 돌리기

컨테이너 안에서:

```bash
bash bin/scenario.sh leak before
```

컨테이너 밖에서 한 번에:

```bash
docker run --rm --memory 1g --cpus 2 -u agent-admin -w /work -v "$PWD":/work \
  -e MEMORY_LIMIT=128 -e AGENT_LEAK_CHUNK_MB=8 -e AGENT_LEAK_INTERVAL=1 \
  -e SCENARIO_MAX_SECONDS=90 -e SCENARIO_SAMPLE_INTERVAL=2 \
  agent-fault-lab bash bin/scenario.sh leak before
```

### 4) 리포트에 쓴 6개 실행을 그대로 재현

| # | 명령 | 리포트 |
|---|---|---|
| 1 | `MEMORY_LIMIT=128 scenario.sh leak before` | 01_OOM Before |
| 2 | `MEMORY_LIMIT=512 scenario.sh leak after` | 01_OOM After |
| 3 | `CPU_MAX_OCCUPY=20 AGENT_FAULT_MODE=cpu scenario.sh cpu before` | 02_CPU Before |
| 4 | `CPU_MAX_OCCUPY=100 AGENT_FAULT_MODE=cpu scenario.sh cpu after` | 02_CPU After |
| 5 | `MULTI_THREAD_ENABLE=true AGENT_FAULT_MODE=deadlock scenario.sh deadlock before` | 03_DEADLOCK Before |
| 6 | `MULTI_THREAD_ENABLE=false AGENT_FAULT_MODE=deadlock scenario.sh deadlock after` | 03_DEADLOCK After |
| 7 | `AGENT_FAULT_MODE=normal scenario.sh normal sched` | 04_BONUS |

---

## 환경변수

### 앱이 요구하는 것 (과제 PDF 4-1 표)

| 항목 | 조건 |
|---|---|
| 실행 계정 | root 가 아닌 일반 사용자 |
| `AGENT_HOME` | 필수 |
| `AGENT_PORT` | 15034 고정 |
| `AGENT_UPLOAD_DIR` | `$AGENT_HOME/upload_files` (디렉터리 존재) |
| `AGENT_KEY_PATH` | `$AGENT_HOME/api_keys` (존재) |
| `AGENT_LOG_DIR` | 존재 + 쓰기 권한 |
| `MEMORY_LIMIT` | 정수 50~512 (MB) |
| `CPU_MAX_OCCUPY` | 정수 10~100 (%) |
| `MULTI_THREAD_ENABLE` | true/false (1/0, yes/no 허용) |
| `secret.key` | `$AGENT_KEY_PATH/secret.key`, 내용 `agent_api_key_test` |
| 네트워크 | `0.0.0.0:15034` 바인딩 가능 |

`scenario.sh` 가 이 조건을 다 갖춰 줍니다. 안 갖춰지면 Boot Sequence 가 해당 단계에서
`[FAIL]` 을 찍고 멈춥니다. 어느 조건이 안 맞는지 바로 보입니다.

### 대체 앱 전용 (재현 시간 조절용)

| 변수 | 기본 | 뜻 |
|---|---|---|
| `AGENT_FAULT_MODE` | `leak` | `leak` / `cpu` / `deadlock` / `normal` |
| `AGENT_LEAK_CHUNK_MB` | 8 | 한 번에 쌓는 양 |
| `AGENT_LEAK_INTERVAL` | 1.0 | 쌓는 주기(초) |
| `AGENT_CPU_GRACE_SAMPLES` | 3 | 임계치 초과가 몇 번 연속이면 끊을지 |
| `AGENT_CPU_INTERVAL` | 1.0 | CPU 측정 주기(초) |
| `AGENT_DEADLOCK_HOLD` | 2.0 | 락을 잡은 채 기다리는 시간(초) |
| `AGENT_NORMAL_SECONDS` | 20 | normal 모드 실행 시간(초) |

### scenario.sh 전용

| 변수 | 기본 | 뜻 |
|---|---|---|
| `SCENARIO_MAX_SECONDS` | 90 | 이 시간이 지나면 관제를 멈춘다 |
| `SCENARIO_SAMPLE_INTERVAL` | 2 | monitor.sh 를 몇 초마다 돌릴지 |

---

## monitor.sh 는 B4-1 것을 고친 것입니다

B4-1 에서 만든 `monitor.sh` 에 열 세 개를 더했습니다.

```
PROC_CPU / PROC_MEM / PROC_RSS   <- 감시 대상 프로세스 하나만의 자원 사용량
```

B4-1 은 시스템 전체 CPU/MEM 을 기록했습니다. 그런데 B4-2 는 과제가
**"시스템 전체 부하가 아닌 특정 프로세스의 CPU 사용률"** 을 식별하라고 요구합니다.
`free` 와 `/proc/stat` 은 시스템 전체라 그 증거로 쓸 수 없습니다. 그래서 `ps -p PID -o %cpu,%mem,rss` 를 추가했습니다.

로그 한 줄이 이렇게 바뀌었습니다.

```
[2026-11-29 03:45:09] PROCESS:agent_leak_app.py PID:15 PROC_CPU:0.6% PROC_MEM:1.2% PROC_RSS:49.8MB SYS_CPU:0.0% SYS_MEM:9.0% DISK_USED:8% FIREWALL:unknown
```

`PROC_*` 와 `SYS_*` 를 나란히 두면 "프로세스만 바쁜가, 시스템이 다 바쁜가" 를 한 줄로 구별할 수 있습니다.

원본은 `mission_b4_1_linux/bin/monitor.sh` 에 그대로 있습니다.

### 로그의 `FIREWALL:unknown` 은 왜 그런가

관제 로그 끝에 `FIREWALL:unknown` 이 찍힙니다. 과제 PDF 의 결과 예시는 `FIREWALL:active` 인데
다릅니다. 이유는 이렇습니다.

`monitor.sh` 의 방화벽 검사는 `ufw` 또는 `firewall-cmd` 를 찾습니다. B4-2 의 Dockerfile 에는
**`ufw` 를 넣지 않았습니다.** 둘 다 없으면 `unknown` 이 됩니다.

일부러 뺐습니다. `ufw` 는 커널의 netfilter 를 건드려서 컨테이너에서 쓰려면 `--privileged` 가
필요합니다. B4-2 는 방화벽을 보는 과제가 아니고(그건 B4-1 이었습니다), 장애 재현에
`--privileged` 를 붙일 이유가 없습니다. 권한을 필요한 만큼만 주는 쪽을 택했습니다.

이 값은 리포트의 증거로 쓰지 않습니다. 세 리포트 모두 `PROC_CPU` / `PROC_RSS` / `SYS_CPU` 와
앱 로그만 근거로 씁니다. 방화벽 상태는 장애 세 종류와 무관합니다.

`active` 로 찍히는 것을 보려면 B4-1 쪽 환경을 쓰면 됩니다. 거기는 `ufw` 가 들어 있고
`--privileged` 로 띄우며, 루트 전용인 `ufw status` 를 읽기 위한 least-privilege sudoers 규칙까지
들어 있습니다.

### 한계도 적어 둡니다

`ps` 의 `%cpu` 는 **프로세스가 태어난 뒤의 평균**입니다. 순간값이 아닙니다.
그래서 CPU 급상승 구간을 볼 때는 `top -b -n2` 의 두 번째 묶음(= 직전 1초 구간)을 같이 봤습니다.
`scenario.sh` 가 cpu 모드에서 그 출력을 `cpu_top.txt` 에 남깁니다.

`RSS` 는 순간값이라 메모리 누수 추이에는 이것만으로 충분합니다.

---

## 만들면서 걸린 것들

실제로 돌려 보지 않으면 몰랐던 것들입니다.

1. **Dockerfile 에서 `iproute2` 를 뺐더니 관제 로그가 한 줄도 안 쌓였습니다.**
   `monitor.sh` 의 포트 Health Check 가 `ss` 명령을 씁니다. `ss` 가 없으면 `[FAIL]` 로 떨어지고,
   Health Check 실패는 `exit 1` 이라 로그 기록 단계까지 가지 않습니다.
   앱은 멀쩡히 15034 를 듣고 있었는데 관제가 "포트 안 열림" 이라고 판단한 것입니다.

2. **`wait` 때문에 스크립트가 영원히 멈췄습니다.**
   `scenario.sh` 끝에서 `wait "$APP_PID"` 로 종료 코드를 받았습니다. 그런데
   `CPU_MAX_OCCUPY=100` 이나 데드락 시나리오에서는 프로세스가 **끝나지 않습니다.**
   `wait` 이 돌아오지 않아 스크립트가 멈췄습니다.
   먼저 `kill -0` 로 생존을 확인하고, 죽은 경우에만 `wait` 하도록 고쳤습니다.
   그리고 "제한 시간까지 살아 있었다" 는 사실 자체가 데드락 리포트의 핵심 증거가 되었습니다.

3. **로그 타임스탬프가 거꾸로 가는 줄이 있었습니다. 원인이 두 개였습니다.**

   보너스 과제로 스레드 재진입 간격을 계산해 보니 **-1967ms** 짜리 값이 나왔습니다.
   시간이 거꾸로 간 것입니다.

   **첫 번째 원인 — 시간을 두 번 읽었다.** 처음엔 이렇게 썼습니다.
   ```python
   time.strftime("%Y-%m-%d %H:%M:%S") + f".{int(time.time()*1000) % 1000:03d}"
   ```
   `strftime` 과 `time.time()` 이 각각 시계를 읽습니다. 두 호출 사이에 초가 넘어가면
   `03:26:01` 의 초와 `02` 의 밀리초가 섞여서 최대 1초쯤 틀어집니다.
   시간을 한 번만 읽도록 고쳤습니다.

   **두 번째 원인 — 컨테이너의 벽시계가 뒤로 점프했다.** 위를 고쳤는데도 음수가 남았습니다.
   `time.time()` 은 벽시계(`CLOCK_REALTIME`)입니다. NTP 가 시각을 맞추면 **뒤로 점프할 수
   있습니다.** colima VM 에서 실제로 그런 일이 일어났습니다. 코드 결함이 아니라
   벽시계의 성질입니다.

   그래서 로그에 **단조 시계(`time.monotonic()`) 경과 시간을 같이 찍도록** 했습니다.
   그 덕분에 점프가 눈에 보입니다. `evidence/normal_sched/app.log` 의 실제 두 줄입니다.
   ```
   [2026-11-29 03:48:01.716] [+   8.351s] [Thread-C] Calculating... (90%)
   [2026-11-29 03:47:59.800] [+   8.410s] [Thread-C] Calculating... (100%)
   ```
   앞의 벽시계는 **1.916초 뒤로** 갔는데, 뒤의 단조 시계는 **0.059초 앞으로** 갔습니다.
   실제로 흐른 시간은 0.059초입니다. 벽시계만 믿으면 "시간이 거꾸로 갔다" 는 결론이 납니다.

   벽시계는 "언제 일어난 일인가"(다른 로그·관제 기록과 맞춰 보기) 용이고,
   단조 시계는 "얼마나 걸렸나"(간격 계산) 용입니다. 간격을 벽시계로 재면 안 됩니다.
   장애 리포트는 타임스탬프를 증거로 쓰니 그냥 둘 수 없는 문제였습니다.
   이 차이가 통계에 얼마나 영향을 주는지는 `reports/04_BONUS_SCHEDULING.md` §2-4 에 표로 적었습니다.

4. **`print(..., flush=True)` 가 없으면 증거가 안 남습니다.**
   파이썬은 출력이 터미널이 아니면 글자를 버퍼에 모아 둡니다. `>> app.log` 로 돌리면
   파일이 한참 0바이트입니다. 장애가 터진 **그 순간**의 로그가 필요한데, 버퍼에 있다가
   프로세스가 SIGKILL 로 죽으면 그 로그는 영원히 사라집니다. (B4-1 에서 겪은 것과 같은 문제)

5. **`$USER` 를 쓰면 안 됩니다.** `docker exec` / `su` / `cron` 에서는 비어 있을 수 있습니다.
   `pwd.getpwuid(os.getuid()).pw_name` 로 커널이 아는 uid 를 직접 조회합니다. (B4-1 에서 겪은 것)

6. **`pkill -f agent_leak_app.py` 는 자기 셸을 죽입니다.**
   `scenario.sh` 의 명령줄에도 그 글자가 들어 있어서 `pkill` 이 자기를 때립니다.
   `pkill -f "[a]gent_leak_app.py"` 로 씁니다. 정규식 `[a]` 는 `a` 하나와 같지만,
   `pkill` 자신의 명령줄에 있는 문자열과는 안 맞습니다. (B4-1 에서 exit 143 으로 겪은 것)

---

## 아직 확인 못 한 것

- **제공 바이너리 `agent-app-leak` 로는 돌려보지 못했습니다.** 파일을 받지 못했습니다.
  위 리포트의 모든 수치는 대체 앱 `app/agent_leak_app.py` 를 돌려서 나온 것입니다.
- **x86 환경에서 돌려보지 못했습니다.** 관측은 전부 aarch64(Apple Silicon) 컨테이너에서 했습니다.
- `MULTI_THREAD_ENABLE=false` 의 After 실행은 1초도 안 되어 끝나서 **관제 샘플이 0개**입니다.
  증거는 앱 로그와 종료 코드 0 뿐입니다. 03_DEADLOCK 리포트에 그렇게 적었습니다.
