# 미션 B4-2 — 컴퓨터가 갑자기 느려지거나 멈췄을 때 원인 찾아 고치기

과정에서 제공한 바이너리 `agent-leak-app` 을 리눅스 컨테이너에서 실행해
장애 세 가지(메모리 누수/OOM, CPU 과점유, 교착상태)를 재현하고,
관제 로그와 시스템 도구 출력을 증거로 모아 GitHub Issue 형식 리포트로 정리한 것입니다.

제출물의 본체는 **코드가 아니라 리포트 3건**입니다.

| 리포트 | 장애 | Before → After |
|---|---|---|
| [`reports/01_OOM.md`](reports/01_OOM.md) | 메모리 누수 → MemoryGuard (SIGKILL) | **21초 종료 → 123초 생존** (`MEMORY_LIMIT` 128→512) |
| [`reports/02_CPU.md`](reports/02_CPU.md) | CPU 과점유 → CpuWorker (SIGTERM) | **37초 종료 → 49초 생존** (`CPU_MAX_OCCUPY` **100→10**) |
| [`reports/03_DEADLOCK.md`](reports/03_DEADLOCK.md) | 교착상태 → 무응답 (프로세스는 살아 있음) | **영구 정지 → 정상 동작** (`MULTI_THREAD_ENABLE` true→false) |
| [`reports/04_BONUS_SCHEDULING.md`](reports/04_BONUS_SCHEDULING.md) | (보너스) 로그 패턴으로 스케줄링 알고리즘 추론 | — |

`evidence/` 안의 모든 파일은 **실제로 돌려서 나온 것**입니다. 손으로 쓴 수치는 없습니다.
리포트가 인용한 로그 132줄은 증거 파일과 한 줄씩 대조해 전부 일치시켰습니다.

---

## 그냥 한 번 돌려보기

```bash
git clone https://github.com/DangChame/mission_b4_2_fault.git
cd mission_b4_2_fault
bash demo.sh
```

제공 바이너리는 `vendor/` 에 들어 있습니다. 따로 받을 것이 없습니다.
`colima` 가 꺼져 있으면 `demo.sh` 가 켭니다.

**Docker 를 쓸 수 없는 컴퓨터라면** 기록된 증거로 대신 보여줄 수 있습니다.

```bash
bash demo.sh --show
```

제공 바이너리는 리눅스 ELF 라서 macOS 에서 직접 실행되지 않습니다. 컨테이너가 필요합니다.

```bash
# Docker 가 없으면
brew install colima docker
colima start --cpu 2 --memory 4
```

---

## 폴더 구조

```
vendor/                 제공 바이너리 (arm64 / x86). 실행 대상
bin/monitor.sh          관제 스크립트. B4-1 것에 프로세스별 열 3개를 더했다
bin/scenario.sh         시나리오 하나를 돌리고 증거를 모으는 스크립트
demo.sh                 평가 시연용. 장애 3종을 한 바퀴 (--show 로 증거만 보기)
docker/                 Ubuntu 22.04 실습 환경
reports/                장애 분석 리포트 3건 + 보너스 1건   <- 제출물의 본체
evidence/               위 리포트가 인용하는 원본 로그
app/agent_leak_app.py   대체 앱. 제공 바이너리를 받기 전에 만든 것 (아래 설명)
docs/요구사항_수행_내역서.md
```

### evidence/ 안에 무엇이 있나

```
evidence/<라벨>/
  env.txt                   그 실행의 환경변수 전체 + 바이너리 sha256
  app.log                   앱 실행 로그 (Boot Sequence ~ 종료)
  monitor.log               monitor.sh 관제 로그 (한 줄 = 한 샘플)
  monitor_sample_NN.txt     각 샘플의 monitor.sh 전체 출력
  proc.txt                  부트로더/워커 PID 와 RSS 비교
  threads.txt               ps -L 스레드별 상태 (샘플마다)
  top.txt                   top -b -n2 출력 (샘플마다)
  result.txt                생존 시간 / 종료 코드 / 마지막 생존 여부
```

| 라벨 | 설정 | 무엇을 보여주나 |
|---|---|---|
| `oom_before` | `MEMORY_LIMIT=128` | 메모리 누수로 21초에 SIGKILL |
| `oom_after` | `MEMORY_LIMIT=512` | 123초 생존 |
| `cpu_before` | `CPU_MAX_OCCUPY=100` | 37초에 SIGTERM |
| `cpu_after` | `CPU_MAX_OCCUPY=10` | 49초 생존 |
| `dl_before` | `MULTI_THREAD_ENABLE=true` | 교착상태, 영구 정지 |
| `dl_after` | `MULTI_THREAD_ENABLE=false` | 정상 동작 |
| `threshold_study/` | `MEMORY_LIMIT` 7가지 | MemoryGuard 발동 조건 실험 |
| `sched_study/` | 워커 3개 경쟁 | 보너스용 대조 실험 |

---

## 돌리는 방법 (직접)

### 컨테이너에 들어가서

```bash
bash docker/run.sh
```

`agent-admin` 계정(uid 1000)으로 `/work` 에 들어갑니다.
**root 로는 앱이 뜨지 않습니다.** Boot Sequence 1단계가 root 를 거부합니다.

### 시나리오 하나

```bash
MEMORY_LIMIT=128 CPU_MAX_OCCUPY=10 MULTI_THREAD_ENABLE=false bash bin/scenario.sh oom_before
```

### 컨테이너 밖에서 한 번에

```bash
docker run --rm --memory 1g --cpus 2 -u agent-admin -w /work -v "$PWD":/work \
  -e MEMORY_LIMIT=128 -e CPU_MAX_OCCUPY=10 -e MULTI_THREAD_ENABLE=false \
  -e SCENARIO_MAX_SECONDS=40 -e SCENARIO_SAMPLE_INTERVAL=3 \
  agent-fault-lab bash bin/scenario.sh oom_before
```

### 리포트에 쓴 여섯 실행을 그대로 재현

| 라벨 | MEMORY_LIMIT | CPU_MAX_OCCUPY | MULTI_THREAD_ENABLE | 제한시간 | 샘플주기 |
|---|---|---|---|---|---|
| `oom_before` | 128 | 10 | false | 60 | 3 |
| `oom_after` | 512 | 10 | false | 120 | 6 |
| `cpu_before` | 512 | 100 | false | 60 | 4 |
| `cpu_after` | 512 | 10 | false | 48 | 6 |
| `dl_before` | 512 | 10 | **true** | 60 | 6 |
| `dl_after` | 512 | 10 | false | 48 | 6 |

---

## 환경변수

### 바이너리가 요구하는 것 (과제 PDF 4-1 표)

| 항목 | 조건 | Boot Sequence 단계 |
|---|---|---|
| 실행 계정 | root 가 아닌 일반 사용자 | 1/6 |
| `AGENT_HOME` 등 필수 환경변수 | 전부 설정 | 2/6 |
| `secret.key` | `$AGENT_KEY_PATH/secret.key`, 내용 `agent_api_key_test` | 3/6 |
| 네트워크 | `0.0.0.0:15034` 바인딩 가능 | 4/6 |
| `AGENT_LOG_DIR` | 존재 + 쓰기 권한 | 5/6 |
| `MEMORY_LIMIT` / `CPU_MAX_OCCUPY` / `MULTI_THREAD_ENABLE` | 범위 안의 값 | 6/6 |

`scenario.sh` 가 이 조건을 다 갖춰 줍니다. 안 갖춰지면 해당 단계에서 멈추고
어느 조건이 안 맞는지 보여줍니다.

실제 통과 출력입니다 (`evidence/oom_before/app.log`).

```
>>> Starting Agent Boot Sequence...
[1/6] Checking User Account               [OK]
   ... Running as service user 'agent-admin' (uid=1000)
[2/6] Verifying Environment Variables     [OK]
   ... All required Envs correct
[3/6] Checking Required Files             [OK]
   ... Verified 'secret.key' with correct key string.
[4/6] Checking Port Availability          [OK]
   ... Port 15034 is available.
[5/6] Verifying Log Permission            [OK]
   ... Log directory is writable: /home/agent-admin/agent/logs
[6/6] Verifying Mission Environment       [OK]
   ... MEMORY_LIMIT=128MB, CPU_MAX_OCCUPY=10%, MULTI_THREAD_ENABLE=False
------------------------------------------------------------
All Boot Checks Passed!
Agent READY
```

### 세 설정이 각각 어느 장애를 부르나

| 설정 | 안전한 값 | 장애를 부르는 값 | 터지는 장애 |
|---|---|---|---|
| `MEMORY_LIMIT` | **257 이상** | **256 이하** | MemoryGuard → SIGKILL |
| `CPU_MAX_OCCUPY` | **50 미만** | **50 이상** | CpuWorker → SIGTERM |
| `MULTI_THREAD_ENABLE` | `false` | `true` | 교착상태 → 영구 정지 |

**`MEMORY_LIMIT` 과 `CPU_MAX_OCCUPY` 의 방향이 반대입니다.**
메모리는 올려야 안전하고, CPU 는 내려야 안전합니다. 이름만 보면 둘 다 "상한" 같은데
`CPU_MAX_OCCUPY` 는 워커가 끌어올릴 **목표 부하**입니다.
`reports/02_CPU.md` §3-1 에 적었습니다.

그리고 **허용 범위와 안전한 값이 어긋나 있습니다.**

- `MEMORY_LIMIT` 허용 50~512 — 그런데 50~256 은 죽습니다 (절반이 위험)
- `CPU_MAX_OCCUPY` 허용 10~100 — 그런데 50~100 은 죽습니다 (절반이 위험)

앱은 Resource Check 에서 경고만 하고 실행을 허용합니다.

```
 [ MEMORY ] Limit: 128MB 		[ WARNING: Recommend Over 256MB ]
 [ CPU    ] Limit: 10%  		[ OK ]
 [ THREAD ] Concurrency: False 		[ OK ]
```

### scenario.sh 전용

| 변수 | 기본 | 뜻 |
|---|---|---|
| `SCENARIO_MAX_SECONDS` | 90 | 이 시간이 지나면 관제를 멈춘다 |
| `SCENARIO_SAMPLE_INTERVAL` | 3 | monitor.sh 를 몇 초마다 돌릴지 |

---

## monitor.sh 는 B4-1 것을 고친 것입니다

B4-1 에서 만든 `monitor.sh` 에 열 세 개를 더했습니다.

```
PROC_CPU / PROC_MEM / PROC_RSS   <- 감시 대상 프로세스 하나만의 자원 사용량
```

B4-1 은 시스템 전체 CPU/MEM 을 기록했습니다. 그런데 B4-2 는 과제가
**"시스템 전체 부하가 아닌 특정 프로세스의 CPU 사용률"** 을 식별하라고 요구합니다.
`free` 와 `/proc/stat` 은 시스템 전체라 그 증거로 쓸 수 없습니다.

로그 한 줄이 이렇게 바뀌었습니다.

```
[2026-11-29 04:17:14] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:0.5% PROC_MEM:1.6% PROC_RSS:66.3MB SYS_CPU:0.0% SYS_MEM:9.0% DISK_USED:8% FIREWALL:unknown
```

`PROC_*` 와 `SYS_*` 를 나란히 두면 "프로세스만 바쁜가, 시스템이 다 바쁜가" 를 한 줄로 구별합니다.

원본은 `mission_b4_1_linux/bin/monitor.sh` 에 그대로 있습니다.

### PID 탐지를 고쳐야 했습니다

제공 바이너리는 PyInstaller 번들이라 **프로세스가 둘**입니다.

```
bootloader PID : 20
worker PID     : 24   <- 관제 대상

[부모/자식 RSS 비교]
  bootloader VmRSS:	    1548 kB
  worker     VmRSS:	   16676 kB
```

셸이 받는 PID(`$!`)는 **부모(부트로더)** 입니다. 부모는 RSS 가 1.5MB 에 고정이고,
스레드가 1개뿐이며, `WCHAN` 이 `do_wait`(자식 기다리는 중)입니다.

**부모를 감시하면 메모리 누수도 CPU 과점유도 교착상태 스레드도 하나도 안 보입니다.**
증거가 통째로 사라집니다.

그래서 `find_app_pid()` 를 "같은 이름 후보 중 **자손이 없는 것(= 잎)** 을 고른다" 로 고쳤습니다.
부모는 자식을 가지고 있으니 탈락하고 실제 워커가 선택됩니다.

제대로 골랐는지는 **앱이 알려 줍니다.**

```
[CRITICAL] [MemoryGuard] Self-terminating process 24 to prevent system instability.
```

앱이 말한 `24` 와 `monitor.sh` 가 기록한 `PID:24` 가 같습니다.

### 한계도 적어 둡니다

`ps` 의 `%cpu` 는 **프로세스가 태어난 뒤의 평균**입니다. 순간값이 아닙니다.
그래서 CPU 구간을 볼 때는 `top -b -n2` 의 두 번째 묶음(= 직전 1초)을 같이 봤습니다.
`scenario.sh` 가 샘플마다 `top.txt` 에 남깁니다.

`RSS` 는 순간값이라 메모리 추이에는 이것만으로 충분합니다.

### 로그의 `FIREWALL:unknown` 은 왜 그런가

`monitor.sh` 의 방화벽 검사는 `ufw` 또는 `firewall-cmd` 를 찾습니다.
B4-2 의 Dockerfile 에는 **`ufw` 를 넣지 않았습니다.** 둘 다 없으면 `unknown` 이 됩니다.

일부러 뺐습니다. `ufw` 는 커널의 netfilter 를 건드려서 컨테이너에서 쓰려면
`--privileged` 가 필요합니다. B4-2 는 방화벽을 보는 과제가 아니고(그건 B4-1 이었습니다),
장애 재현에 `--privileged` 를 붙일 이유가 없습니다.

이 값은 리포트의 증거로 쓰지 않습니다. 세 리포트 모두 `PROC_CPU` / `PROC_RSS` / `SYS_CPU` 와
앱 로그만 근거로 씁니다.

---

## app/agent_leak_app.py 는 무엇인가

처음에는 `agent-app-leak.zip` 을 받지 못해서, 과제 PDF 에 적힌 조건만 보고
대체 앱을 직접 만들어 그걸로 과제를 했습니다. 뒤늦게 zip 을 받아 **제공 바이너리로
전부 다시 돌렸고, 리포트도 다시 썼습니다.**

대체 앱을 지우지 않고 남겨 둔 이유는 두 가지입니다.

1. **보너스 과제의 대조 실험 도구로 씁니다.** 제공 바이너리의 워커들은 CPU 를 두고
   경쟁하지 않아서 스케줄링 알고리즘을 판별할 수 없습니다. 경쟁 상황을 만들려면
   쉬지 않고 계산하는 워커가 필요했습니다. `reports/04_BONUS_SCHEDULING.md` §4 참고.
2. 제공 바이너리 없이도 `bin/monitor.sh` / `bin/scenario.sh` 를 시험할 수 있습니다.

리포트의 모든 수치는 **제공 바이너리** 기준입니다.
대체 앱 기준인 것은 보너스 리포트 §4 의 대조 실험뿐이고, 거기에 그렇게 적어 뒀습니다.

---

## 만들면서 걸린 것들

실제로 돌려 보지 않으면 몰랐던 것들입니다.

**1. Dockerfile 에서 `iproute2` 를 뺐더니 관제 로그가 한 줄도 안 쌓였습니다.**
`monitor.sh` 의 포트 Health Check 가 `ss` 명령을 씁니다. `ss` 가 없으면 `[FAIL]` 로 떨어지고,
Health Check 실패는 `exit 1` 이라 로그 기록 단계까지 가지 않습니다.
앱은 멀쩡히 15034 를 듣고 있었는데 관제가 "포트 안 열림" 이라고 판단한 것입니다.

**2. `wait` 때문에 스크립트가 영원히 멈췄습니다.**
`scenario.sh` 끝에서 `wait` 으로 종료 코드를 받았습니다. 그런데 살아남는 시나리오
(데드락, `CPU_MAX_OCCUPY=10`)에서는 프로세스가 **끝나지 않습니다.**
먼저 `kill -0` 로 생존을 확인하고, 죽은 경우에만 `wait` 하도록 고쳤습니다.
그리고 "제한 시간까지 살아 있었다" 는 사실 자체가 데드락 리포트의 핵심 증거가 되었습니다.

**3. 감시 대상 PID 를 잘못 고르면 증거가 전부 사라집니다.** 위 monitor.sh 절 참고.
이게 이번 과제에서 가장 큰 함정이었습니다.

**4. 증거 파일에 두 실행이 섞였습니다.**
`top.txt` / `threads.txt` 는 샘플마다 `>>` 로 덧붙이는 파일입니다. 비우지 않고 다시
돌리면 두 실행의 로그가 한 파일에 섞입니다. 실제로 03:30 실행과 03:38 실행이
같은 파일에 들어갔습니다. `scenario.sh` 가 실행 전에 지우도록 고쳤습니다.
**리포트가 인용하는 증거는 한 실행에서 나온 것이어야 합니다.**

**5. `MEMORY_LIMIT=512` 인데 525MB 까지 가고도 안 죽었습니다.**
`=128` 일 때는 150MB 에서 죽었는데요. 판정식이 `heap >= limit` 이라면 설명이 안 됩니다.
`MEMORY_LIMIT` 을 7가지 값으로 바꿔가며 따로 실험해서 알아냈습니다 —
**MemoryGuard 는 `MEMORY_LIMIT` 이 256 이하일 때만 발동합니다.**
기록은 `evidence/threshold_study/` 에, 분석은 `reports/01_OOM.md` §3-3 에 있습니다.

**6. 앱이 보고하는 CPU 와 OS 가 측정한 CPU 가 다릅니다.**
앱은 `Current Load: 48.41%` 라고 하는데 `top` 은 `%CPU 5.0 / 97.5 id`, `TIME+ 0:00.34` 입니다.
35초에 CPU 시간 0.34초면 1% 입니다. **앱의 보고값은 실제 CPU 사용량이 아닙니다.**
`reports/02_CPU.md` §3-3 에 적었습니다. 지표를 맹목적으로 믿으면 안 되고 교차 확인해야 합니다.

**7. 벽시계는 뒤로 갈 수 있습니다.**
대체 앱의 로그를 분석하다가 스레드 재진입 간격이 **-1967ms** 로 나오는 것을 발견했습니다.
원인이 둘이었습니다. (a) 시계를 두 번 읽던 코드 (b) **colima VM 의 벽시계가 NTP 보정으로
약 1.9초 뒤로 점프.** `time.time()` 은 `CLOCK_REALTIME` 이라 뒤로 갈 수 있습니다.
그래서 로그에 `time.monotonic()` 경과 시간을 같이 찍게 했습니다.

```
[2026-11-29 04:49:22.665] [+   0.001s] [Thread-A] Calculating... (10%)
                           ^^^^^^^^^^ 단조 시계. 간격 계산은 이것으로 해야 한다
```

간격 표준편차가 **192.1ms → 2.3ms** 로 떨어졌습니다. 한 번의 점프가 통계를 80배 넘게
부풀리고 있었습니다. (이 현상은 간헐적이라 지금 `evidence/sched_study/` 로그에는
역행 지점이 없습니다. 로그 형식에 단조 시계가 들어 있는 이유가 이것입니다.)

**8. `pkill -f agent-leak-app` 은 자기 셸을 죽입니다.**
`scenario.sh` 의 명령줄에도 그 글자가 들어 있어서 `pkill` 이 자기를 때립니다.
`pkill -f "[a]gent-leak-app"` 으로 씁니다. 정규식 `[a]` 는 `a` 하나와 같지만
`pkill` 자신의 명령줄과는 안 맞습니다. (B4-1 에서 exit 143 으로 겪은 것)

---

## 아직 확인 못 한 것

- **x86 환경에서 돌려보지 못했습니다.** 관측은 전부 aarch64(Apple Silicon) 컨테이너에서
  했습니다. `vendor/agent-leak-app-x86` 은 저장소에 있고 `scenario.sh` 가 `uname -m` 으로
  골라 쓰지만, 실행 확인은 arm64 만 했습니다.
- **`CPU_MAX_OCCUPY` 가 몇에서 죽는지 정확한 경계**를 좁히지 못했습니다.
  `=100` 에서 57.37% 에 죽고, `=10` 에서는 안 죽는 것만 확인했습니다.
  `=40` / `=60` / `=80` 을 돌려야 합니다. `reports/02_CPU.md` §3-2.
- **Heap 리셋 지점의 계산식**을 모릅니다. `limit=260` 은 275MB 에서, `=512` 는 525MB 에서
  리셋됩니다. 바이너리 내부는 보지 않았습니다 (과제 제약: 디컴파일·리버스 엔지니어링 금지).
- **제공 바이너리의 워커를 경쟁 상태로 만드는 방법**을 찾지 못했습니다.
  그래서 보너스 과제는 대조 실험으로 우회했습니다 (`reports/04_BONUS_SCHEDULING.md` §4).
