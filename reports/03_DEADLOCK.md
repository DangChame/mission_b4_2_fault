# [Bug] 멀티스레드 환경에서 교착상태(Deadlock) 발생으로 프로세스 영구 무응답

> 미션 B4-2 장애 분석 리포트 3/3 — Deadlock
> 대상: 과정 제공 바이너리 `agent-leak-app-arm64`
> 관측 환경: Ubuntu 22.04 컨테이너 (aarch64, CPU 2개, 메모리 상한 1GB)
> 관측 일시: 2026-11-29 04:21 (컨테이너 시간, UTC)
> 증거 원본: `evidence/dl_before/`, `evidence/dl_after/`
> 재현: `MEMORY_LIMIT=512 CPU_MAX_OCCUPY=10 MULTI_THREAD_ENABLE=true bash bin/scenario.sh dl_before`

## 1. Description (현상 설명)

`MULTI_THREAD_ENABLE=true` 로 실행하면 Boot Sequence 6단계를 모두 통과하고 워커 2개가
트랜잭션 처리를 시작합니다. 그런데 **시작 약 7초 뒤부터 모든 것이 멈춥니다.**

- **프로세스가 죽지 않습니다.** 제한 시간 60초가 지나도 PID 가 그대로 있습니다.
- **종료 메시지가 없습니다.** `CRITICAL` 도, 스택 트레이스도, 종료 코드도 없습니다.
- **로그가 멈춥니다.** `04:21:10.683` 이후 한 줄도 나오지 않습니다.
- **CPU 와 메모리가 변하지 않습니다.** 관제 8개 샘플(57초 구간)이 사실상 같은 값입니다.

앞의 두 장애와 **증상의 종류가 다릅니다.**

| | OOM | CPU | **Deadlock** |
|---|---|---|---|
| 프로세스 | 죽는다 (137) | 죽는다 (143) | **살아 있다** |
| 종료 로그 | 있다 | 있다 | **없다** |
| 자원 사용 | 메모리 상승 | (앱 보고값만 상승) | **둘 다 정지** |
| 탐지 난이도 | 쉽다 (죽었으니 안다) | 보통 | **어렵다** |

이것이 데드락이 운영에서 가장 까다로운 이유입니다. **프로세스가 살아 있으니 감시 도구가
"정상" 으로 판정합니다.** 실제로 이 미션의 `monitor.sh` Health Check 도 PID 와 포트가
살아 있으므로 `[OK]` 를 찍습니다. 서비스는 전혀 응답하지 않는데 관제는 초록불입니다.

발생 조건:

| 항목 | 값 |
|---|---|
| 실행 계정 | `agent-admin` (uid 1000, non-root) |
| `MULTI_THREAD_ENABLE` | **true** |
| `MEMORY_LIMIT` | 512 (메모리 장애가 먼저 터지지 않게 높게) |
| `CPU_MAX_OCCUPY` | 10 (CPU 장애가 먼저 터지지 않게 낮게) |

재현율 100% 입니다.

**앱이 시작할 때 미리 경고합니다.** Boot Sequence 직후 Resource Check 에서:

```
 [ THREAD ] Concurrency: True 		[ WARNING ]
--------------------------------------------------
 >>> SYSTEM WARNING: POTENTIAL DEADLOCK IN CONCURRENT MODE.
```

`MULTI_THREAD_ENABLE=false` 일 때는 같은 자리에 `SYSTEM STATUS: STABLE` 이 찍힙니다.
즉 **설정만 보고도 예측 가능한 장애**입니다.

## 2. Evidence & Logs (증거 자료)

### 2-1. PID 는 존재한다

`evidence/dl_before/result.txt` — 제한 시간 60초에 도달한 시점입니다.

```
elapsed   : 65s
samples   : 8
exit code : -
            (제한 시간까지 종료되지 않았다)

[제한 시간 도달 시점의 프로세스 생존 여부]
살아 있음 (bootloader 20 / worker 24)
```

`ps -ef` 출력입니다.

```
agent-a+      20       1  0 04:21 ?        00:00:00 /work/vendor/agent-leak-app-arm64
agent-a+      24      20  0 04:21 ?        00:00:00 /work/vendor/agent-leak-app-arm64
```

두 줄 다 `TIME` 열이 **`00:00:00`** 입니다. 65초를 살아 있었는데 **누적 CPU 시간이 0초**입니다.

이 조합이 데드락의 서명입니다.

- CPU 장애라면 `TIME` 이 올라갑니다
- 정상 작동이라면 조금씩이라도 올라갑니다
- **아무 일도 하지 않으면서 살아 있으면** 0 입니다

**프로세스가 두 개인 것도 주목해야 합니다.** 제공 바이너리는 PyInstaller 로 묶여 있어서
부트로더(PID 20)가 실제 워커(PID 24)를 띄웁니다. 자세한 내용은 2-5 에 적었습니다.

### 2-2. 스레드별 상태 — `wchan` 이 결정적 증거다

`ps -L` 로 스레드 단위로 봤습니다. `evidence/dl_before/threads.txt` 의 마지막 샘플(t+57s)입니다.

```
    PID     TID STAT %CPU %MEM WCHAN                  COMMAND
     24      24 SNl   0.0  0.4 futex_wait_queue       agent-leak-app-
     24      83 SNl   0.0  0.4 futex_wait_queue       agent-leak-app-
     24      84 SNl   0.0  0.4 futex_wait_queue       agent-leak-app-
[VmRSS] VmRSS:	   16800 kB
```

열별로 읽습니다.

| 열 | 값 | 뜻 |
|---|---|---|
| `TID` | 24 / 83 / 84 | 메인 스레드 1개 + 워커 2개. 스레드가 **사라지지 않았다** |
| `STAT` | `SNl` | `S` = Sleeping, **`N` = 낮은 우선순위**, `l` = multi-threaded |
| `%CPU` | 0.0 | 세 스레드 모두 CPU 를 안 쓴다 |
| `WCHAN` | **`futex_wait_queue`** | **커널 안에서 futex 대기 큐에 들어가 있다** |

**`STAT` 의 `N` 은 앱 로그와 맞습니다.** 부팅 직후 이 줄이 찍혔습니다.

```
2026-11-29 04:21:01,638 [INFO] [SafetyGuard] Process priority lowered (nice=10).
```

앱이 스스로 nice 값을 10 으로 올렸다고 말하고, `ps` 가 `N`(낮은 우선순위)으로 확인해 줍니다.
로그와 시스템 상태가 서로를 뒷받침합니다.

**`WCHAN` 이 핵심입니다.** "Wait CHANnel" 의 약자로, **이 스레드가 커널의 어느 함수에서
잠들어 있는지**를 알려줍니다.

`futex` 는 "Fast Userspace Mutex" 입니다. 리눅스에서 락을 구현하는 기본 장치입니다.

1. 락이 비어 있으면 사용자 공간에서 원자적 연산 하나로 잡습니다. **커널에 안 들어갑니다.**
   그래서 "Fast" 입니다.
2. 락이 이미 잡혀 있으면 커널에 들어가서 `futex_wait` 를 호출하고 잠듭니다.
   이때 `WCHAN` 이 `futex_wait_queue` 가 됩니다.
3. 락을 쥔 쪽이 놓을 때 `futex_wake` 로 대기 큐의 스레드를 깨웁니다.

즉 `futex_wait_queue` 는 **"다른 누군가가 락을 놓아 줄 때까지 커널에서 잠들어 있다"**
는 뜻입니다. 바쁜 루프로 기다리는 것도, 타임아웃을 기다리는 것도, I/O 를 기다리는 것도
아닙니다. **락을 기다립니다.**

워커 스레드 **둘 다** 이 상태라는 것이 결론을 확정합니다. 하나만 그렇다면 다른 하나가
일을 하다가 곧 놓아 줄 수도 있습니다. 둘 다라면 **깨워 줄 사람이 없습니다.**

**시간에 따른 변화도 증거입니다.** 첫 샘플(t+0s)은 이랬습니다.

```
    PID     TID STAT %CPU %MEM WCHAN                  COMMAND
     24      24 SN    1.0  0.4 do_select              agent-leak-app-
```

스레드가 **1개**이고 `do_select`(= `sleep` 류의 대기)입니다. 아직 워커를 띄우기 전입니다.
그 뒤 워커 2개가 생기고, 둘 다 `futex_wait_queue` 로 들어가 끝까지 그대로입니다.

### 2-3. 마지막 로그 지점 — 순환 대기가 자원 이름까지 남았다

`evidence/dl_before/app.log` 의 마지막 부분입니다.

```
2026-11-29 04:21:03,651 [WARNING] [AgentWorker] Initializing concurrent transaction processors...
2026-11-29 04:21:03,651 [WARNING] [System] CAUTION: Strict resource locking is enabled.
2026-11-29 04:21:08,668 [INFO] [Worker-Thread-1] Process Started. Attempting to lock [Shared_Memory_A]...
2026-11-29 04:21:08,668 [INFO] [AgentWorker][Worker-Thread-2] Process Started. Attempting to lock [Socket_Pool_B]...
2026-11-29 04:21:08,668 [INFO] [AgentWorker] Waiting for worker threads to complete transactions...
2026-11-29 04:21:08,668 [INFO] [AgentWorker][Worker-Thread-1] LOCK ACQUIRED: [Shared_Memory_A]. (Holding...)
2026-11-29 04:21:08,669 [INFO] [AgentWorker][Worker-Thread-2] LOCK ACQUIRED: [Socket_Pool_B]. (Holding...)
2026-11-29 04:21:08,669 [INFO] [AgentWorker][Worker-Thread-1] Processing critical data in Memory A...
2026-11-29 04:21:08,669 [INFO] [AgentWorker][Worker-Thread-2] Establishing network connections in Pool B...
2026-11-29 04:21:10,681 [INFO] [AgentWorker][Worker-Thread-1] Need resource [Socket_Pool_B] to finish job.
2026-11-29 04:21:10,682 [INFO] [AgentWorker][Worker-Thread-1] WAITING for [Socket_Pool_B]... (Status: BLOCKED)
2026-11-29 04:21:10,682 [INFO] [AgentWorker][Worker-Thread-2] Need resource [Shared_Memory_A] to write logs.
2026-11-29 04:21:10,683 [INFO] [AgentWorker][Worker-Thread-2] WAITING for [Shared_Memory_A]... (Status: BLOCKED)
```

**자원 이름이 그대로 적혀 있어서** 추론할 것이 거의 없습니다. 타임스탬프 순으로 읽습니다.

| 시각 | 사건 |
|---|---|
| `03.651` | 동시 트랜잭션 처리기 시작. `Strict resource locking is enabled` 경고 |
| `08.668` | Thread-1 이 **`Shared_Memory_A` 를 잡는다** (`LOCK ACQUIRED ... Holding`) |
| `08.669` | Thread-2 가 **`Socket_Pool_B` 를 잡는다** |
| `08.669` | 각자 **쥔 채로** 작업 중 (Memory A 처리 / Pool B 연결) |
| (약 2초) | — |
| `10.681` | Thread-1 이 **`Socket_Pool_B` 가 필요하다** 고 말한다 (`to finish job`) |
| `10.682` | Thread-1 → `WAITING for [Socket_Pool_B]... BLOCKED` |
| `10.682` | Thread-2 가 **`Shared_Memory_A` 가 필요하다** 고 말한다 (`to write logs`) |
| `10.683` | Thread-2 → `WAITING for [Shared_Memory_A]... BLOCKED` |
| 이후 | 로그 없음. 영구 정지 |

그림으로 쓰면 이렇습니다.

```
   Thread-1 ── 쥐고 있음 ──> [Shared_Memory_A] <── 기다림 ── Thread-2
       │                                                      ▲
       └── 기다림 ──> [Socket_Pool_B] ── 쥐고 있음 ───────────┘
```

원이 닫혀 있습니다. Thread-1 은 Thread-2 가 `Socket_Pool_B` 를 놓기를 기다리고,
Thread-2 는 Thread-1 이 `Shared_Memory_A` 를 놓기를 기다립니다.
둘 다 자기가 쥔 것을 놓지 않습니다. **어느 쪽도 먼저 움직일 수 없습니다.**

`[AgentWorker] Waiting for worker threads to complete transactions...` 도 읽어야 합니다.
**메인 스레드까지 워커를 기다리고 있습니다.** 그래서 프로세스 전체가 멈춥니다.
워커 둘만 멈추고 메인은 살아 있다면 로그라도 계속 나왔을 것입니다.

### 2-4. monitor.sh 관제 로그 — 완전한 정체

`evidence/dl_before/monitor.log` 전체입니다. 8개 샘플, 57초 구간입니다.

```
[2026-11-29 04:21:03] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:1.0% PROC_MEM:0.4% PROC_RSS:16.3MB SYS_CPU:0.5% SYS_MEM:7.8% DISK_USED:8% FIREWALL:unknown
[2026-11-29 04:21:11] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:0.1% PROC_MEM:0.4% PROC_RSS:16.4MB SYS_CPU:0.5% SYS_MEM:7.9% DISK_USED:8% FIREWALL:unknown
[2026-11-29 04:21:19] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:0.0% PROC_MEM:0.4% PROC_RSS:16.4MB SYS_CPU:0.0% SYS_MEM:7.9% DISK_USED:8% FIREWALL:unknown
[2026-11-29 04:21:27] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:0.0% PROC_MEM:0.4% PROC_RSS:16.4MB SYS_CPU:0.5% SYS_MEM:7.9% DISK_USED:8% FIREWALL:unknown
[2026-11-29 04:21:35] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:0.0% PROC_MEM:0.4% PROC_RSS:16.4MB SYS_CPU:0.5% SYS_MEM:7.9% DISK_USED:8% FIREWALL:unknown
[2026-11-29 04:21:44] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:0.0% PROC_MEM:0.4% PROC_RSS:16.4MB SYS_CPU:0.0% SYS_MEM:7.9% DISK_USED:8% FIREWALL:unknown
[2026-11-29 04:21:52] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:0.0% PROC_MEM:0.4% PROC_RSS:16.4MB SYS_CPU:0.0% SYS_MEM:7.9% DISK_USED:8% FIREWALL:unknown
[2026-11-29 04:22:00] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:0.0% PROC_MEM:0.4% PROC_RSS:16.4MB SYS_CPU:0.0% SYS_MEM:7.9% DISK_USED:8% FIREWALL:unknown
```

두 번째 샘플부터 마지막까지 **`PROC_CPU:0.0%` / `PROC_MEM:0.4%` / `PROC_RSS:16.4MB` 가
완전히 동일**합니다. `PROC_RSS` 가 소수점 한 자리까지 똑같습니다.

첫 샘플만 `PROC_CPU:1.0%` 인데, 그때는 아직 Boot Sequence 직후라 일을 하고 있었습니다.
워커가 BLOCKED 로 들어간 뒤부터 0.0% 로 떨어지고 끝까지 그대로입니다.

이 "변화 없음" 이 증거입니다. 일하는 프로세스는 아무리 조금이라도 수치가 흔들립니다.
**완전히 정지한 것은 아무 코드도 실행되지 않고 있다는 뜻입니다.**

그리고 `SYS_CPU` 가 0.0~0.5% 입니다. **시스템은 한가합니다.** 데드락은 CPU 를 먹지 않습니다.
자원 사용량만 보는 감시로는 이 장애를 절대 못 잡습니다.

### 2-5. 감시 대상을 잘못 고르면 이 증거가 전부 사라진다

제공 바이너리는 PyInstaller 번들이라 프로세스가 **두 개**입니다.

```
bootloader PID : 20
worker PID     : 24   <- 관제 대상

[부모/자식 RSS 비교]
  bootloader VmRSS:	    1548 kB
  worker     VmRSS:	   16676 kB
```

셸이 받는 PID(`$!`)는 **부모(부트로더)** 입니다. 부모는

- RSS 가 1.5MB 에 고정이고
- 스레드가 1개뿐이며
- `WCHAN` 이 `do_wait` (자식이 끝나기를 기다림)

입니다. 부모를 감시하면 **스레드 3개도, `futex_wait_queue` 도, 정지한 RSS 도 안 보입니다.**
"스레드 1개가 자식을 기다리는 중" 이라는, 데드락과 무관한 그림만 남습니다.

그래서 `monitor.sh` 의 `find_app_pid()` 를 고쳤습니다.

```bash
# 같은 이름의 후보 중 "자손이 없는 것(= 잎)" 을 고른다.
# 부모는 자식을 가지고 있으니 탈락하고, 실제 워커가 선택된다.
```

제대로 골랐는지는 OOM 시나리오에서 교차 검증됩니다. 앱이 스스로 PID 를 찍어 주기 때문입니다.

```
[CRITICAL] [MemoryGuard] Self-terminating process 24 to prevent system instability.
```

앱이 말한 `24` 와 `monitor.sh` 가 고른 PID 가 같습니다.

## 3. Root Cause Analysis (원인 분석)

### 3-1. 락 획득 순서가 반대다

로그가 순서를 그대로 보여 줍니다.

```
Thread-1 :  Shared_Memory_A  →  Socket_Pool_B
Thread-2 :  Socket_Pool_B    →  Shared_Memory_A
```

두 워커 각각은 **아무 문제가 없습니다.** 하나만 보면 "자원 두 개를 잡아서 일한다" 일 뿐입니다.
문제는 **둘을 같이 돌릴 때** 생깁니다. 잡는 순서가 서로 반대입니다.

이것이 데드락이 발견하기 어려운 이유입니다. 버그가 한 함수 안에 있지 않고,
**두 함수 사이의 관계**에 있습니다. 각 파일을 따로 리뷰하면 안 보입니다.

자원 이름이 의미를 담고 있다는 점도 눈여겨볼 만합니다.

- Thread-1 은 메모리에서 데이터를 처리하다가 **결과를 보내려고** 소켓이 필요해집니다
  (`Need resource [Socket_Pool_B] to finish job`)
- Thread-2 는 네트워크 연결을 만들다가 **로그를 남기려고** 메모리가 필요해집니다
  (`Need resource [Shared_Memory_A] to write logs`)

둘 다 자연스러운 요구입니다. 실무에서 이런 모양이 흔히 생깁니다.
"처리 후 전송" 과 "전송 중 로깅" 이 서로의 자원을 필요로 하는 구조입니다.

### 3-2. 교착상태 4대 조건 — 네 개가 모두 성립한다

데드락은 아래 네 조건이 **동시에** 성립할 때만 생깁니다 (Coffman 조건).
이번 관측 결과가 네 개 전부에 해당하는지 하나씩 맞춰 봅니다.

| 조건 | 뜻 | 이번 사례에서 성립하는 근거 |
|---|---|---|
| **상호 배제**<br>(Mutual Exclusion) | 자원을 한 번에 하나만 쓸 수 있다 | `LOCK ACQUIRED: [Shared_Memory_A]` 가 Thread-1 에만 찍혔다. `Strict resource locking is enabled` 경고도 이 뜻이다 |
| **점유 대기**<br>(Hold and Wait) | 잡은 것을 쥔 채로 다른 것을 기다린다 | `LOCK ACQUIRED ... (Holding...)` 뒤에 `WAITING for ...` 가 찍힌다. **놓지 않고** 기다린다 |
| **비선점**<br>(No Preemption) | 남이 쥔 것을 강제로 빼앗을 수 없다 | `futex_wait_queue` 는 "놓아 줄 때까지 잠든다" 는 상태다. 빼앗는 경로가 없다 |
| **순환 대기**<br>(Circular Wait) | 대기 관계가 원을 이룬다 | A→B, B→A. 2-3 의 그림 그대로 |

네 개 중 **하나만 깨면 데드락은 생기지 않습니다.** 이것이 해결책의 출발점입니다 (4-4 참고).

### 3-3. 식사하는 철학자들 — 왜 이 비유를 쓰는가

데드락의 교과서적 비유입니다. 둥근 식탁에 철학자 다섯이 앉아 있고, 사람 사이마다
포크가 하나씩 놓여 있습니다(총 다섯 개). 스파게티를 먹으려면 **포크 두 개**가 필요합니다.

모두가 "왼쪽 포크를 먼저 집고, 그다음 오른쪽 포크를 집는다" 는 규칙을 따르면
다섯이 동시에 왼쪽 포크를 집는 순간 — 모두가 오른쪽 포크를 영원히 기다립니다.
각자 하나를 쥔 채로 하나를 기다리고, 그 대기가 식탁을 한 바퀴 돌아 원을 이룹니다.

이번 사례는 **철학자 2명, 포크 2개** 버전입니다. Thread-1 이 왼쪽부터, Thread-2 가
오른쪽부터 집습니다. 그래서 바로 원이 닫힙니다.

이 비유에서 가장 유명한 해법이 **"한 명만 반대로 집게 한다"** 입니다.
그러면 순환이 끊어집니다. 코드로 옮기면 "모든 스레드가 락을 같은 순서로 잡는다" 입니다.
이것이 4-4 의 1번입니다.

### 3-4. OS 가 왜 안 고쳐 주는가

리눅스 커널은 사용자 공간의 데드락을 **감지하지도, 해결하지도 않습니다.**

커널이 보는 것은 "스레드 83이 어떤 futex 를 기다린다" 뿐입니다. 그게 영원히 안 끝날지,
1초 뒤에 끝날지 구별할 방법이 없습니다. 영원히 기다리는 것과 오래 기다리는 것은
커널 입장에서 같은 모양입니다.

데드락을 자동으로 감지하려면 **자원 할당 그래프**를 만들어서 사이클을 찾아야 합니다.
그런데 futex 는 "빠른" 락이라, 경쟁이 없을 때는 커널에 들어오지도 않습니다.
커널은 누가 어떤 락을 쥐고 있는지 **전체 그림을 가지고 있지 않습니다.**
그 그림을 유지하려면 모든 락 획득을 커널에 보고해야 하고, 그러면 futex 의 장점이 사라집니다.

그래서 리눅스는 **감지를 포기하고 성능을 택했습니다.** 데드락 방지는 애플리케이션 책임입니다.
(커널 자신의 락에는 `lockdep` 이라는 검증 도구가 있지만, 커널 개발용이고
사용자 프로그램의 락은 보지 않습니다.)

이 설계 때문에 데드락은 **아무도 알려 주지 않는 장애**가 됩니다.
프로세스는 살아 있고, 자원은 안 쓰고, 커널은 조용합니다. 사용자가 "응답이 없다" 고
신고할 때까지 모릅니다.

이번 앱은 예외적으로 친절합니다. 시작할 때 `POTENTIAL DEADLOCK IN CONCURRENT MODE` 라고
미리 경고하고, 멈추기 직전에 어떤 자원을 기다리는지 이름까지 적어 줍니다.
실제 서비스에서는 이런 로그가 없는 쪽이 보통입니다.

## 4. Workaround & Verification (조치 및 검증)

### 4-1. 조치 내용

환경변수 `MULTI_THREAD_ENABLE` 을 **true → false** 로 바꿨습니다.

```bash
MEMORY_LIMIT=512 CPU_MAX_OCCUPY=10 MULTI_THREAD_ENABLE=false bash bin/scenario.sh dl_after
```

이 조치는 다른 두 장애와 성격이 다릅니다. OOM/CPU 에서는 임계치를 바꿔 **증상이 나타나는
시점을 옮겼을** 뿐이었습니다. 여기서는 **교착상태 4대 조건 중 하나(순환 대기)를 실제로
제거**합니다.

동시 실행이 없으면 두 워커가 같은 시점에 락을 쥐는 상황이 생기지 않습니다.
대기 관계가 만들어지지 않으므로 원도 생기지 않습니다.

대신 **병렬성을 포기합니다.** 그래서 이것도 근본 해결은 아닙니다.
동시 트랜잭션 처리를 위해 만든 기능을 끄는 것이기 때문입니다.

### 4-2. Before & After 비교

| 항목 | Before (`MULTI_THREAD_ENABLE=true`) | After (`MULTI_THREAD_ENABLE=false`) |
|---|---|---|
| 결과 | **영구 정지 (데드락)** | **정상 동작** |
| 제한 시간까지 생존 | 살아 있음 (하지만 멈춤) | 살아 있음 (**일하면서**) |
| 관제 샘플 | 8개 — 2번째부터 전부 동일 | 6개 — 계속 변한다 |
| `PROC_CPU` | **0.0% 고정** | 0.5 ~ 1.0% |
| `PROC_RSS` | **16.4MB 고정** | 16.3 → **366.6MB** (일을 하고 있다) |
| 스레드 수 | 3 (메인 + 워커 2) | 1 |
| `WCHAN` | **`futex_wait_queue` × 3** | `do_select` (정상 대기) |
| Resource Check | `POTENTIAL DEADLOCK IN CONCURRENT MODE` | `SYSTEM STATUS: STABLE` |
| 마지막 로그 | `WAITING for [Shared_Memory_A]... BLOCKED` (멈춤) | `[CpuWorker] Current Load: 10.00%` (계속 나옴) |

After 의 앱 로그는 끝까지 계속 나옵니다.

```
2026-11-29 04:20:51,326 [INFO] [CpuWorker] Peak reached (10.00%). Starting cooldown...
2026-11-29 04:20:52,334 [INFO] [CpuWorker] Current Load: 10.00%
2026-11-29 04:20:54,451 [INFO] [CpuWorker] Cooldown complete (5.00%). Resuming load increase...
2026-11-29 04:20:55,459 [INFO] [CpuWorker] Current Load: 5.00%
```

**가장 분명한 차이는 `PROC_RSS` 입니다.** Before 는 16.4MB 에 고정이고,
After 는 366.6MB 까지 올라갑니다. 같은 프로그램인데 한쪽은 아무 일도 안 하고
한쪽은 메모리를 쓰면서 일합니다. "멈췄다" 를 수치로 보여주는 가장 좋은 지표입니다.

### 4-3. 근본 해결 제안

4대 조건 중 **어느 것을 깰 것인가**로 정리하면 선택지가 분명해집니다.

**1. 락 획득 순서를 통일한다 — 순환 대기를 깬다. (가장 권장)**

모든 스레드가 락을 **같은 순서로** 잡게 합니다. 예를 들어 항상
`Shared_Memory_A` → `Socket_Pool_B` 순서로만 잡기로 정하고, 코드 전체가 그 규칙을 따릅니다.

순서가 같으면 원이 닫힐 수 없습니다. 먼저 A 를 잡은 쪽이 반드시 먼저 끝납니다.
**병렬성을 그대로 유지하면서** 데드락을 없앱니다. 그래서 이것이 1번입니다.
락이 많으면 "락마다 번호를 매기고 번호 오름차순으로만 잡는다" 로 규칙화합니다.

이번 사례에 적용하면 Thread-2 가 `Socket_Pool_B` 를 먼저 잡는 대신
`Shared_Memory_A` → `Socket_Pool_B` 순서로 바꾸면 됩니다.

**2. 락을 놓는 것을 빼먹지 않게 한다.**

`acquire` / `release` 를 직접 쓰면, 사이에서 예외가 나거나 조기 반환하면
락이 **영원히 잡힌 채로** 남습니다. 그러면 그 락을 기다리는 모든 스레드가 멈춥니다.
데드락과 증상이 똑같은데 원인은 다릅니다(순환이 아니라 유실).
파이썬이라면 `with lock:`, C++ 이라면 RAII 로 이 경로를 아예 없앱니다.

**3. 타임아웃을 건다 — 비선점을 깬다.**

영원히 기다리지 않게 합니다. 정해진 시간 안에 못 잡으면 **쥐고 있던 것까지 놓고**
물러나 재시도합니다.

**데드락이 "영구 정지" 에서 "로그가 남는 실패" 로 바뀝니다.**
운영에서 이게 큰 차이입니다. 영구 정지는 아무도 모르지만, 실패 로그는 알림을 걸 수 있습니다.

주의할 점은 모두가 동시에 물러나고 동시에 재시도하면 같은 충돌이 반복될 수 있다는 것입니다
(라이브락). 재시도 간격에 무작위를 섞어야 합니다.

**4. 자원을 하나로 합친다 — 점유 대기를 없앤다.**

`Shared_Memory_A` 와 `Socket_Pool_B` 를 항상 같이 쓴다면 락 하나로 보호합니다.
잡을 것이 하나면 "하나를 쥔 채로 다른 하나를 기다리는" 상황이 생길 수 없습니다.
단점은 경쟁이 늘어 병렬성이 떨어지는 것입니다.

다만 이번 사례에서는 맞지 않습니다. 메모리와 소켓은 성격이 다른 자원이고,
한쪽만 필요한 작업도 있을 것이기 때문입니다.

**5. 락을 안 쓰는 설계로 바꾼다 — 상호 배제를 피한다.**

스레드들이 공유 자원을 직접 잡는 대신 **큐로 작업을 넘기게** 합니다.
자원을 한 스레드만 소유하면 락이 필요 없습니다.
이번 사례라면 "로그 쓰기" 를 별도 스레드에 큐로 넘기면 Thread-2 가
`Shared_Memory_A` 를 잡을 이유가 사라집니다. 설계 변경이 크지만 방향은 이쪽이 맞습니다.

**6. 감시에 "무응답" 항목을 추가한다 — 고치는 게 아니라 알아채기 위한 것.**

이 장애의 가장 무서운 점은 **관제가 초록불**이라는 것입니다 (1번 절 참고).
PID 와 포트만 보는 Health Check 로는 절대 못 잡습니다. 추가해야 할 것은 이렇습니다.

- **실제 요청을 보내 응답을 확인한다.** 포트가 열려 있는지가 아니라,
  요청을 넣어 정상 응답이 오는지를 봅니다 (액티브 헬스 체크).
- **로그 최신성을 본다.** `monitor.sh` 가 앱 로그 파일의 수정 시각을 보고,
  "N분 동안 한 줄도 안 늘었다" 면 경고합니다. 지금 구조에 가장 쉽게 붙일 수 있습니다.
- **스레드 상태를 본다.** `ps -L` 의 `WCHAN` 이 모든 워커에서 `futex_wait_queue` 이고
  `%CPU` 가 0 인 상태가 계속되면 데드락 의심으로 올립니다. 2-2 에서 쓴 증거를 자동화하는 것입니다.
- **`PROC_RSS` 가 완전히 고정된 것을 신호로 쓴다.** 4-2 에서 본 것처럼, 일하는 프로세스는
  RSS 가 움직입니다. 소수점까지 똑같은 값이 N번 연속되면 정지 의심입니다.

1번 + 2번을 코드 수정으로, 3번을 안전망으로, 6번을 운영 장치로 — 이 조합을 권합니다.

### 4-4. 이 앱에 한정한 즉시 대응

운영 중에 이 증상이 나오면 순서는 이렇습니다.

1. `ps -L` 로 `WCHAN` 을 확인해 데드락인지 판정 (2-2)
2. 앱 로그의 마지막 `WAITING for [...]` 줄로 어느 자원 쌍인지 확인 (2-3)
3. `MULTI_THREAD_ENABLE=false` 로 재시작 — 서비스는 느려지지만 멈추지는 않는다
4. 1~2 의 기록을 붙여 개발팀에 락 순서 수정 요청

3번을 먼저 하고 1~2 를 나중에 하면 **증거가 사라집니다.** 재시작하면 멈춘 프로세스가
없어지고, 다음 재현을 기다려야 합니다. 진단을 먼저 하는 순서가 중요합니다.
