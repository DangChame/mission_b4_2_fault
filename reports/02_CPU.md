# [Bug] CPU 과점유에 의한 Watchdog 보호 조치로 프로세스 종료 (SIGTERM)

> **[2026-11-29 추가] 이 리포트는 과정 제공 바이너리가 아니라 대체 앱(`app/agent_leak_app.py`) 으로
> 돌린 증거를 가지고 쓴 것입니다.** 뒤늦게 `agent-app-leak.zip` 을 받아 제공 바이너리로 전부
> 다시 돌렸고, 그 결과와 대체 앱과 달랐던 점은 [README 의 "제공 바이너리로 재실행한 결과"](../README.md)
> 에 정리했습니다. 실행 증거는 `evidence/` 에 있습니다 (제공 바이너리 기준).
>
> 특히 **`CPU_MAX_OCCUPY` 의 조치 방향이 반대**입니다. 아래 본문은 "값을 올리면 더 오래 산다" 고
> 적고 있는데, 제공 바이너리에서는 값을 올리면 `CpuWorker` 가 그 목표까지 부하를 끌어올려
> 오히려 더 빨리 죽습니다.

> 미션 B4-2 장애 분석 리포트 2/3 — CPU Spike / Latency
> 관측 환경: Ubuntu 22.04 컨테이너 (aarch64, **CPU 2개 할당**), Python 3.10.12
> 관측 일시: 2026-11-29 03:46~03:47 (컨테이너 시간, UTC)
> 증거 원본: 대체 앱으로 돌린 것이고, 지금 `evidence/cpu_before/`, `evidence/cpu_after/` 에는 제공 바이너리 증거가 들어 있습니다

## 1. Description (현상 설명)

`agent_leak_app.py` 를 CPU 모드로 실행하면 Boot Sequence 8단계를 통과한 뒤 작업을 시작하는데,
**약 12초 뒤** 터미널에

```
[SYSTEM] WATCHDOG: INITIATING EMERGENCY ABORT (SIGTERM)
>>> [SYSTEM] SELF-TERMINATED (CPU Occupancy Exceeded) <<<
```

가 찍히며 프로세스가 사라집니다. 셸이 받은 종료 코드는 **143** 입니다.

`143 = 128 + 15` 이고 15번 시그널은 `SIGTERM` 입니다.
OOM 케이스의 `137`(SIGKILL)과 **다른 번호**인 것이 중요합니다. 같은 "자기 종료" 지만
정책이 다릅니다. 이 차이는 3-3 에 적었습니다.

발생 조건:

| 항목 | 값 |
|---|---|
| 실행 계정 | `agent-admin` (uid 1000, non-root) |
| `CPU_MAX_OCCUPY` | **20** (%) |
| `MEMORY_LIMIT` | 128 (MB) |
| 임계치 초과 허용 횟수 | 12회 연속 (`AGENT_CPU_GRACE_SAMPLES=12`) |
| 컨테이너 CPU 할당 | 2개 |

재현율 100% 입니다.

## 2. Evidence & Logs (증거 자료)

### 2-1. 핵심 증거 — 프로세스는 100%, 시스템은 절반이 한가하다

이 장애에서 가장 중요한 증거입니다. `top -b -n2 -d 1 -p <PID>` 의 **두 번째 묶음**
(= 직전 1초 구간의 순간값) 입니다. `evidence/cpu_before/cpu_top.txt`

```

    PID USER      PR  NI    VIRT    RES    SHR S  %CPU  %MEM     TIME+ COMMAND
     15 agent-a+  20   0   14600   9996   5504 R 100.0   0.2   0:05.64 python3

top - 03:46:34 up 31 min,  0 users,  load average: 0.10, 0.08, 0.13
Tasks:   1 total,   1 running,   0 sleeping,   0 stopped,   0 zombie
%Cpu(s): 49.8 us,  0.0 sy,  0.0 ni, 50.2 id,  0.0 wa,  0.0 hi,  0.0 si,  0.0 st
MiB Mem :   3904.8 total,   2917.3 free,    180.4 used,    807.1 buff/cache
MiB Swap:      0.0 total,      0.0 free,      0.0 used.   3573.0 avail Mem 

    PID USER      PR  NI    VIRT    RES    SHR S  %CPU  %MEM     TIME+ COMMAND
     15 agent-a+  20   0   14600   9996   5504 R 100.0   0.2   0:06.65 python3
```

두 숫자를 나란히 놓고 보십시오.

| 지표 | 값 | 뜻 |
|---|---|---|
| 프로세스 `%CPU` | **100.0%** | 이 프로세스가 코어 하나를 꽉 쓰고 있다 |
| 시스템 `%Cpu(s)` us | **49.8%** | 전체 CPU 중 절반만 사용자 코드에 쓰이고 있다 |
| 시스템 `%Cpu(s)` id | **50.2%** | 나머지 절반은 **놀고 있다** |
| 프로세스 상태 `S` | **R** | Running. 대기 중이 아니라 계속 돌고 있다 |
| 프로세스 `RES` | 9996KB (≈9.8MB) | 메모리는 거의 안 쓴다 |

코어가 2개인 환경에서 **프로세스 100% / 시스템 49.8%** 는 산수가 맞습니다.
단일 스레드가 코어 하나를 독점하고, 다른 코어는 비어 있습니다.
`id`(idle)가 50.2% 라는 것은 **시스템 전체가 바쁜 것이 아니라는 뜻**입니다.

과제가 요구하는 "시스템 전체 부하가 아닌 특정 프로세스의 CPU 사용률이 급격히 상승하는
구간을 식별" 이 바로 이 표입니다. 만약 시스템 전체 부하 문제였다면 `id` 가 0 에 가깝고
`Tasks` 에 바쁜 프로세스가 여러 개 보여야 합니다. 그렇지 않습니다. `Tasks: 1 total, 1 running` 입니다.

`load average: 0.10` 도 같은 얘기를 합니다. 코어 2개 시스템에서 load 2.0 이면 포화인데
0.10 입니다. 시스템은 여유가 있고, 범인은 프로세스 하나입니다.

### 2-2. monitor.sh 관제 로그

`evidence/cpu_before/monitor.log`

```
[2026-11-29 03:46:29] PROCESS:agent_leak_app.py PID:15 PROC_CPU:131% PROC_MEM:0.2% PROC_RSS:9.8MB SYS_CPU:50.0% SYS_MEM:8.6% DISK_USED:8% FIREWALL:unknown
[2026-11-29 03:46:33] PROCESS:agent_leak_app.py PID:15 PROC_CPU:91.5% PROC_MEM:0.2% PROC_RSS:9.8MB SYS_CPU:50.5% SYS_MEM:8.5% DISK_USED:8% FIREWALL:unknown
[2026-11-29 03:46:37] PROCESS:agent_leak_app.py PID:15 PROC_CPU:96.6% PROC_MEM:0.2% PROC_RSS:9.8MB SYS_CPU:50.2% SYS_MEM:8.4% DISK_USED:8% FIREWALL:unknown
```

OOM 케이스와 **정확히 반대 모양**입니다.

| 지표 | OOM 케이스 | 이 케이스 |
|---|---|---|
| `PROC_RSS` | 25.8 → 121.8MB (상승) | **9.8MB 고정** |
| `PROC_CPU` | 0.5 ~ 1.0% (한가) | **91 ~ 131%** |
| `SYS_CPU` | 0.0 ~ 1.5% | **50.0 ~ 50.5%** (코어 2개 중 1개) |

메모리가 전혀 안 움직이는 것이 중요합니다. 메모리 누수가 아니라는 반증입니다.

**`PROC_CPU:131%` 는 왜 100% 를 넘었나.**
`monitor.sh` 가 쓰는 `ps -o %cpu` 는 **프로세스가 태어난 뒤의 누적 CPU 시간 ÷ 경과 시간**입니다.
순간값이 아니라 평균입니다. 첫 샘플은 경과 시간이 2초밖에 안 되는데, 그 사이 인터프리터 기동
구간이 섞여 들어가 분모가 작게 잡히면 100% 를 넘는 값이 나옵니다.
그래서 이 리포트는 급상승 구간의 **순간값 증거로 `top -b -n2` 를 쓰고**,
`monitor.log` 의 `PROC_CPU` 는 "계속 높은 상태가 유지된다" 는 추세 증거로만 씁니다.
이 한계는 README 의 monitor.sh 절에도 적어 뒀습니다.

### 2-3. 프로그램 실행 로그 — Watchdog 이 스스로 밝힌다

`evidence/cpu_before/app.log`

```
[2026-11-29 03:46:27.991] [+   0.002s] [Watchdog] policy active. CPU_MAX_OCCUPY=20%
[2026-11-29 03:46:27.991] [+   0.002s] [Worker] compute task started (busy loop)
[2026-11-29 03:46:28.991] [+   1.002s] [Worker] cycle=1 CPU=100.0% / max=20% spin=878929
[2026-11-29 03:46:28.992] [+   1.003s] [WARNING] [Watchdog] CPU occupancy over threshold (100.0% > 20%) 1/12
[2026-11-29 03:46:29.991] [+   2.002s] [Worker] cycle=2 CPU=100.0% / max=20% spin=869885
[2026-11-29 03:46:29.992] [+   2.003s] [WARNING] [Watchdog] CPU occupancy over threshold (100.0% > 20%) 2/12
...
[2026-11-29 03:46:40.050] [+  12.060s] [Worker] cycle=12 CPU=100.0% / max=20% spin=27635
[2026-11-29 03:46:40.050] [+  12.060s] [WARNING] [Watchdog] CPU occupancy over threshold (100.0% > 20%) 12/12
[2026-11-29 03:46:40.050] [+  12.060s] [CRITICAL] [Watchdog] CPU occupancy exceeded 20% for 12 consecutive samples.
[SYSTEM] WATCHDOG: INITIATING EMERGENCY ABORT (SIGTERM)
>>> [SYSTEM] SELF-TERMINATED (CPU Occupancy Exceeded) <<<
```

여기서 네 가지를 읽을 수 있습니다.

1. **첫 샘플부터 이미 100.0% 입니다.** 바쁜 루프는 시작하자마자 코어를 꽉 채웁니다.
   급상승에 걸리는 시간이 1초 미만이라는 뜻입니다. 관제 주기가 분 단위라면
   이 급상승 구간 자체를 한 샘플도 못 잡고 지나칠 수 있습니다.
   (`monitor.log` 첫 줄이 `PROC_CPU:131%` 인 것도 같은 얘기입니다 — 이미 포화 상태였습니다)
2. **경고가 1/12 부터 12/12 까지 한 번도 끊기지 않고 올라갑니다.**
   중간에 0 으로 리셋된 적이 없습니다. 일시적 급증이 아니라 **지속적 과점유**입니다.
3. **종료는 오류가 아니라 정책입니다.** `[Watchdog]` 이 자기 이름을 밝히고,
   `exceeded 20% for 12 consecutive samples` 라고 근거를 적고 끊습니다.
   스택 트레이스도, 예외도 없습니다.
4. **`spin` 값이 매번 다릅니다.** 바쁜 루프가 실제로 계산을 하고 있었다는 증거입니다.
   `sleep` 으로 시간만 때운 게 아닙니다.

### 2-4. 종료 코드

`evidence/cpu_before/result.txt`

```
ended at  : 2026-11-29 03:46:40
elapsed   : 12s
samples   : 3
exit code : 143
            (128+15 = SIGTERM. Watchdog 가 SIGTERM 으로 끊었다)

[제한 시간 도달 시점의 프로세스 생존 여부]
죽었음
```

## 3. Root Cause Analysis (원인 분석)

### 3-1. 애플리케이션 결함 — 양보 없는 바쁜 루프

`app/agent_leak_app.py` 의 `run_cpu_spike()` 안입니다.

```python
while time.time() < deadline:
    spin = (spin * 31 + 7) % 1000003
```

조건을 만족할 때까지 **쉬지 않고** 계산만 합니다. `time.sleep()` 도, I/O 대기도 없습니다.
이것을 바쁜 대기(busy-wait) 또는 스핀 루프라고 합니다.

운영체제 입장에서 이 프로세스는 "항상 실행 가능한 상태" 입니다. 그래서 스케줄러가 CPU 를
배정할 수 있는 모든 틈에 이 프로세스를 올립니다. 결과적으로 코어 하나를 독점합니다.

실무에서 이 모양이 나오는 경로는 보통 이렇습니다.

- **완료를 기다리는 폴링 루프에 대기를 안 넣음.** `while not done: pass` 꼴.
  `time.sleep(0.01)` 한 줄만 있으면 CPU 점유가 100% → 1% 로 떨어집니다.
- **종료 조건이 틀린 루프.** 끝날 조건이 영원히 만족되지 않아 계속 돕니다.
- **정규식 백트래킹 폭발.** 입력 하나가 지수적 탐색을 유발합니다.
- **O(n²) 이상 알고리즘에 큰 입력.** 평소엔 괜찮다가 데이터가 커지면 터집니다.

### 3-2. OS 동작 원리 — 왜 "시스템 지연" 이 생기는가

CPU 과점유 프로세스 하나가 왜 시스템 전체를 느리게 만드는지가 핵심입니다.

리눅스의 기본 스케줄러는 CFS(Completely Fair Scheduler)입니다. 실행 가능한 프로세스들에게
CPU 시간을 "공평하게" 나눠 줍니다. 공평하다는 것은 **각자가 받는 몫이 줄어든다**는 뜻입니다.

평소에는 대부분의 프로세스가 I/O 를 기다리며 자고 있습니다(상태 `S`). 그래서 실행 가능한
프로세스가 몇 개 안 되고, 각자 필요할 때 바로 CPU 를 받습니다.
여기에 **절대 자지 않는** 프로세스가 하나 끼면 상황이 바뀝니다.

1. **대기 시간이 늘어난다.** 다른 프로세스가 "지금 CPU 주세요" 했을 때,
   스핀 루프가 자기 타임 슬라이스를 다 쓸 때까지 기다려야 합니다.
   이 지연이 응답 시간(latency)으로 나타납니다. **처리량은 그대로인데 응답이 느려지는** 모양입니다.
2. **컨텍스트 스위치 비용이 늘어난다.** 스케줄러가 프로세스를 갈아 끼울 때마다
   레지스터를 저장/복원하고, **CPU 캐시가 무효화**됩니다. 스핀 루프가 캐시를 자기 데이터로
   채워 놓으면, 다음 프로세스는 캐시 미스부터 시작합니다. 이게 눈에 안 보이는 느려짐의 큰 부분입니다.
3. **코어가 남아 있어도 안심할 수 없다.** 이번 관측에서는 코어가 2개여서 `id` 가 49.8% 였습니다.
   운영 서버에서 이런 프로세스가 코어 수만큼 늘어나면 `id` 가 0 이 되고, 그 순간부터
   모든 요청이 눈에 보이게 느려집니다. 스핀 루프 하나는 "코어 하나를 영구히 잃는" 것과 같습니다.
4. **발열과 전력.** 코어가 100% 로 계속 돌면 온도가 올라가고, 서버/노트북은 클럭을 낮춥니다
   (thermal throttling). 그러면 **나머지 코어의 성능까지 떨어집니다.** 하는 일 없이 전체가 느려집니다.

### 3-3. 왜 SIGKILL 이 아니고 SIGTERM 인가

OOM 케이스는 `SIGKILL`(137), 이 케이스는 `SIGTERM`(143) 입니다. 의도된 차이입니다.

| | SIGKILL (9) | SIGTERM (15) |
|---|---|---|
| 프로세스가 잡을 수 있나 | **못 잡는다.** 커널이 즉시 끊는다 | **잡을 수 있다.** 핸들러를 돌릴 수 있다 |
| 정리할 틈 | 없다 | 있다 (파일 닫기, 버퍼 비우기, 연결 정리) |
| 쓰는 상황 | 지금 당장 끊어야 할 때 | 질서 있게 끝내 달라고 요청할 때 |

메모리 누수는 **시스템 전체 불안정**으로 번집니다. 메모리가 더 늘어나면 커널 OOM Killer 가
엉뚱한 프로세스를 죽일 수 있고, 그 사이 스와핑으로 시스템 전체가 멈춘 것처럼 됩니다.
정리할 시간조차 위험하므로 즉시 끊습니다 → SIGKILL.

CPU 과점유는 **느려지지만 멈추지는 않습니다.** 시스템은 계속 돌아갑니다.
그래서 정리할 틈을 주는 쪽이 낫습니다. 쓰던 파일을 제대로 닫고, 로그 버퍼를 비우고,
진행 중인 작업을 기록으로 남길 수 있습니다 → SIGTERM.

이 판단은 운영에서 중요합니다. SIGTERM 으로 끊으면 다음 재시작 때 "어디까지 했는지" 를
알 수 있고, SIGKILL 로 끊으면 그 정보가 사라집니다.

## 4. Workaround & Verification (조치 및 검증)

### 4-1. 조치 내용

환경변수 `CPU_MAX_OCCUPY` 를 **20% → 100%** 로 올렸습니다.

```bash
export CPU_MAX_OCCUPY=100
AGENT_FAULT_MODE=cpu bash bin/scenario.sh cpu after
```

임시 조치입니다. 과점유를 없앤 게 아니라 "과점유라고 판단하는 기준" 을 올려서
Watchdog 이 발동하지 않게 한 것입니다. 인과를 확정하기 위한 실험입니다.

### 4-2. Before & After 비교

| 항목 | Before (`CPU_MAX_OCCUPY=20`) | After (`CPU_MAX_OCCUPY=100`) |
|---|---|---|
| 생존 시간 | **12초 (강제 종료)** | **39초 (제한 시간까지 생존)** |
| 완료한 작업 cycle | 12 | 40 |
| 종료 코드 | **143 (SIGTERM)** | **종료 안 됨** |
| 제한 시간 도달 시 생존 | 죽었음 | **살아 있음 (PID 15)** |
| Watchdog 경고 누적 | 12회 **연속** → 발동 | 19회 (최대 **5회 연속**) → 발동 안 함 |
| 측정 CPU | 100.0% | 95.7 ~ 100.0% |
| `PROC_RSS` | 9.8MB 고정 | 9.8MB 고정 |

After 의 관제 로그 (`evidence/cpu_after/monitor.log`) 입니다.

```
[2026-11-29 03:46:42] PROCESS:agent_leak_app.py PID:15 PROC_CPU:131% PROC_MEM:0.2% PROC_RSS:9.8MB SYS_CPU:50.5% SYS_MEM:8.1% DISK_USED:8% FIREWALL:unknown
[2026-11-29 03:46:52] PROCESS:agent_leak_app.py PID:15 PROC_CPU:95.7% PROC_MEM:0.2% PROC_RSS:9.8MB SYS_CPU:50.2% SYS_MEM:8.0% DISK_USED:8% FIREWALL:unknown
[2026-11-29 03:47:02] PROCESS:agent_leak_app.py PID:15 PROC_CPU:98.5% PROC_MEM:0.2% PROC_RSS:9.8MB SYS_CPU:50.5% SYS_MEM:8.1% DISK_USED:8% FIREWALL:unknown
[2026-11-29 03:47:12] PROCESS:agent_leak_app.py PID:15 PROC_CPU:99.5% PROC_MEM:0.2% PROC_RSS:9.8MB SYS_CPU:50.7% SYS_MEM:8.1% DISK_USED:8% FIREWALL:unknown
```

제한 시간에 도달했을 때 `ps` 로 확인한 결과 (`evidence/cpu_after/result.txt`):

```
[제한 시간 도달 시점의 프로세스 생존 여부]
살아 있음 (PID 15)

[ps -ef | grep agent_leak_app]
agent-a+      15       1 99 03:46 ?        00:00:41 python3 /work/app/agent_leak_app.py

[ps -L -p 15 -o pid,tid,stat,pcpu,pmem,wchan:22,comm]
    PID     TID STAT %CPU %MEM WCHAN                  COMMAND
     15      15 R     100  0.2 -                      python3
```

읽을 점은 셋입니다.

- **CPU 는 똑같이 100% 입니다.** 임계치를 올려도 과점유는 그대로입니다.
  `CPU_MAX_OCCUPY` 는 **증상을 신고하는 기준**일 뿐, CPU 사용량을 제한하는 장치가 아닙니다.
  이것이 이 조치가 임시인 이유입니다. 경보를 끈 것이지 문제를 고친 것이 아닙니다.
- **`PROC_RSS` 는 39초 내내 9.8MB 로 고정**입니다. 메모리 장애와의 구별이 After 에서도 유지됩니다.
- `STAT` 가 `R` 입니다. 내내 한 번도 자지 않고 계속 실행 상태였습니다.
  `ps` 의 `TIME` 이 `00:00:41` 인데 관제 루프가 센 `elapsed` 는 39초입니다. 둘의 기준이 다릅니다 —
  `TIME` 은 프로세스가 태어난 뒤의 누적 CPU 시간이고, `elapsed` 는 Boot Sequence 가 끝난 뒤부터 센 값입니다.

### 4-3. 관측 중 발견한 경계 조건 — 임계치를 100 으로 두면 간헐적으로 걸린다

After 실행에서 Watchdog 경고가 **19회** 찍혔습니다. 0회가 아닙니다.
그런데 가장 길게 이어진 것이 **5회 연속**이고, 발동 조건인 12회에는 닿지 못했습니다.

```
[2026-11-29 03:46:49.059] [+   8.054s] [Worker] cycle=8 CPU=100.0% / max=100% spin=95041
[2026-11-29 03:46:49.060] [+   8.054s] [WARNING] [Watchdog] CPU occupancy over threshold (100.0% > 100%) 1/12
[2026-11-29 03:46:50.059] [+   9.054s] [Worker] cycle=9 CPU=100.0% / max=100% spin=738994
[2026-11-29 03:46:50.060] [+   9.054s] [WARNING] [Watchdog] CPU occupancy over threshold (100.0% > 100%) 2/12
```

판정식이 `usage > cpu_max` 인데, 실제 측정값이 정확히 100.000 이 아니라
부동소수점 계산으로 100.0000x 가 나오는 샘플이 섞입니다. 로그에는 소수점 한 자리까지만
찍으니 둘 다 `100.0%` 로 보이지만, 비교에서는 한쪽만 참이 됩니다.

그래서 경고가 **간헐적으로** 뜨고, 경계에 못 미친 샘플이 끼면 카운터가 0 으로 리셋됩니다.
39초 동안 경고는 19회 떴지만 최대 연속은 5회였고, 12회 연속에 도달하지 못해 종료되지 않았습니다.

운영 관점에서 이건 교훈이 있습니다. **임계치를 측정 가능한 최댓값과 같게 두면
경보가 켜졌다 꺼졌다 합니다.** 알림을 받는 쪽은 "한 번 울렸는데 보니까 정상" 이 반복됩니다.
이런 경보는 금방 무시당합니다. 임계치는 최댓값보다 낮은 지점에 두고,
"N회 연속" 같은 조건을 붙여야 쓸 만한 알림이 됩니다.

### 4-4. 근본 해결 제안

우선순위 순입니다.

1. **루프에 양보를 넣는다.** 폴링 루프라면 `time.sleep(0.01)` 한 줄로 CPU 점유가
   100% → 1% 수준으로 떨어집니다. 가장 적은 변경으로 가장 큰 효과입니다.
   파이썬에서는 `threading.Event().wait(timeout)` 이 더 낫습니다. 대기 중에 깨울 수 있습니다.
2. **폴링을 이벤트로 바꾼다.** 1번이 응급 처치라면 이것이 설계 수정입니다.
   무언가를 기다린다면 `select` / `epoll` / 큐 / 조건 변수를 씁니다. 그러면 프로세스가
   **자고 있다가** 일이 생길 때 깨어납니다. CPU 를 한 번도 낭비하지 않습니다.
3. **알고리즘을 본다.** 계산 자체가 무거운 경우(정규식 백트래킹, O(n²))라면 1·2번으로는
   안 됩니다. 프로파일러(`cProfile`, `py-spy`)로 어디서 시간을 쓰는지 찾아야 합니다.
   `py-spy` 는 돌고 있는 프로세스에 붙어서 볼 수 있어 운영 중 진단에 유용합니다.
4. **OS 레벨로 가둔다.** 코드를 못 고치는 상황(외부 바이너리 등)이면 울타리를 칩니다.
   - `nice` / `renice` 로 우선순위를 낮춘다 → 다른 프로세스가 먼저 CPU 를 받는다
   - `cgroup` 의 `cpu.max` 로 **하드 상한**을 건다 → 아무리 돌아도 정해진 몫만 쓴다
   - `systemd` 서비스면 `CPUQuota=50%` 한 줄
   이 방법은 과점유를 **못 하게** 막습니다. `CPU_MAX_OCCUPY` 처럼 신고만 하는 게 아닙니다.
   근본 해결 전까지 시스템을 지키는 가장 확실한 수단입니다.
5. **경보 임계치를 손본다.** 4-3 에서 본 문제입니다. 임계치를 측정 최댓값과 같게 두지 말고,
   "N회 연속 초과" 조건을 유지합니다. 그리고 과점유 경보는 `PROC_CPU` 가 아니라
   `top` 류의 순간값으로 판단해야 합니다 (2-2 참고).
