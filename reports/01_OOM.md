# [Bug] agent_leak_app 실행 15초 후 메모리 보호 정책(MemoryGuard)에 의한 강제 종료

> **[2026-11-29 추가] 이 리포트는 과정 제공 바이너리가 아니라 대체 앱(`app/agent_leak_app.py`) 으로
> 돌린 증거를 가지고 쓴 것입니다.** 뒤늦게 `agent-app-leak.zip` 을 받아 제공 바이너리로 전부
> 다시 돌렸고, 그 결과와 대체 앱과 달랐던 점은 [README 의 "제공 바이너리로 재실행한 결과"](../README.md)
> 에 정리했습니다. 실행 증거는 `evidence/` 에 있습니다 (제공 바이너리 기준).

> 미션 B4-2 장애 분석 리포트 1/3 — Memory Leak / OOM
> 관측 환경: Ubuntu 22.04 컨테이너 (aarch64), Python 3.10.12, 컨테이너 메모리 상한 1GB
> 관측 일시: 2026-11-29 03:45~03:46 (컨테이너 시간, UTC)
> 증거 원본: 대체 앱으로 돌린 것이고, 지금 `evidence/` 에는 제공 바이너리 증거(`oom_before/`, `oom_after/`)가 들어 있습니다

## 1. Description (현상 설명)

`agent_leak_app.py` 를 일반 계정(`agent-admin`, uid 1000)으로 실행하면 Boot Sequence 8단계를
모두 통과하고 정상적으로 작업을 시작합니다. 그런데 **약 15초 뒤** 터미널에

```
>>> [SYSTEM] SELF-TERMINATED (Memory Limit Exceeded) <<<
```

가 찍히며 프로세스가 사라집니다. 셸이 받은 종료 코드는 **137** 입니다.

`137 = 128 + 9` 이고 9번 시그널은 `SIGKILL` 입니다. 즉 애플리케이션이 **스스로를 SIGKILL 로
끊었습니다.** 외부에서 누가 죽인 것도 아니고, 커널 OOM Killer 가 개입한 것도 아닙니다.
`dmesg` 에 `Out of memory: Killed process` 기록은 없었습니다.

발생 조건은 이렇습니다.

| 항목 | 값 |
|---|---|
| 실행 계정 | `agent-admin` (uid 1000, non-root) |
| `MEMORY_LIMIT` | **128** (MB) |
| `CPU_MAX_OCCUPY` | 20 (%) |
| `MULTI_THREAD_ENABLE` | true |
| 누수 chunk / 주기 | 8MB / 1초 |

재현율은 100% 입니다. 같은 설정으로 돌리면 매번 같은 지점에서 죽습니다.

## 2. Evidence & Logs (증거 자료)

### 2-1. monitor.sh 관제 로그 — 메모리만 선형으로 오른다

`bin/monitor.sh` 를 2초마다 돌려 수집한 결과입니다. (`evidence/leak_before/monitor.log`)

```
[2026-11-29 03:45:06] PROCESS:agent_leak_app.py PID:15 PROC_CPU:1.0% PROC_MEM:0.6% PROC_RSS:25.8MB SYS_CPU:1.5% SYS_MEM:8.4% DISK_USED:8% FIREWALL:unknown
[2026-11-29 03:45:09] PROCESS:agent_leak_app.py PID:15 PROC_CPU:0.6% PROC_MEM:1.2% PROC_RSS:49.8MB SYS_CPU:0.0% SYS_MEM:9.0% DISK_USED:8% FIREWALL:unknown
[2026-11-29 03:45:12] PROCESS:agent_leak_app.py PID:15 PROC_CPU:0.6% PROC_MEM:1.8% PROC_RSS:73.8MB SYS_CPU:0.5% SYS_MEM:9.6% DISK_USED:8% FIREWALL:unknown
[2026-11-29 03:45:15] PROCESS:agent_leak_app.py PID:15 PROC_CPU:0.6% PROC_MEM:2.5% PROC_RSS:97.8MB SYS_CPU:0.5% SYS_MEM:10.2% DISK_USED:8% FIREWALL:unknown
[2026-11-29 03:45:18] PROCESS:agent_leak_app.py PID:15 PROC_CPU:0.5% PROC_MEM:3.1% PROC_RSS:121.8MB SYS_CPU:0.5% SYS_MEM:11.0% DISK_USED:8% FIREWALL:unknown
```

여기서 중요한 것은 **무엇이 오르고 무엇이 안 오르는가** 입니다.

| 지표 | 처음 | 마지막 | 변화 |
|---|---|---|---|
| `PROC_RSS` (프로세스 물리 메모리) | 25.8MB | 121.8MB | **+96.0MB, 약 4.7배** |
| `PROC_MEM` (프로세스 메모리 점유율) | 0.6% | 3.1% | +2.5%p |
| `PROC_CPU` (프로세스 CPU) | 1.0% | 0.5% | 거의 변화 없음 (내내 1.0% 이하) |
| `SYS_CPU` (시스템 전체 CPU) | 1.0% | 0.5% | 거의 변화 없음 (0.0~1.5% 사이) |
| `DISK_USED` | 8% | 8% | 변화 없음 |

**메모리만 오르고 CPU 와 디스크는 가만히 있습니다.** 이것이 CPU 과점유 장애와 구별되는
가장 중요한 증거입니다. 계산량이 많아서 느려진 게 아니라, 쓰고 안 버리는 것이 쌓이는 중입니다.

RSS 증가 폭도 균일합니다. 3초 간격 샘플에서 약 24MB — 8MB/초 그대로입니다.
**선형**이라는 것은 특정 입력에 반응한 일시적 급증이 아니라, 정상 동작이 반복될 때마다
일정량이 쌓인다는 뜻입니다.

### 2-2. 프로그램 실행 로그 — 종료 직전 구간

`evidence/leak_before/app.log` 발췌입니다.

```
[2026-11-29 03:45:05.202] [+   0.002s] [MemoryGuard] policy active. MEMORY_LIMIT=128MB
[2026-11-29 03:45:05.202] [+   0.002s] [Worker] cache task started. chunk=8MB interval=1.0s
...
[2026-11-29 03:45:15.295] [+  10.112s] [Worker] cycle=11 cached_chunks=11 RSS=97.8MB / limit=128MB
[2026-11-29 03:45:16.302] [+  11.119s] [Worker] cycle=12 cached_chunks=12 RSS=105.8MB / limit=128MB
[2026-11-29 03:45:17.309] [+  12.126s] [Worker] cycle=13 cached_chunks=13 RSS=113.8MB / limit=128MB
[2026-11-29 03:45:18.316] [+  13.133s] [Worker] cycle=14 cached_chunks=14 RSS=121.8MB / limit=128MB
[2026-11-29 03:45:19.323] [+  14.140s] [Worker] cycle=15 cached_chunks=15 RSS=129.8MB / limit=128MB
[2026-11-29 03:45:19.324] [+  14.141s] [CRITICAL] [MemoryGuard] Memory limit exceeded (130MB >= 128MB) / (Recommend Over 256MB)
[2026-11-29 03:45:19.324] [+  14.141s] [CRITICAL] [MemoryGuard] Self-terminating process 15 to prevent system instability.
>>> [SYSTEM] SELF-TERMINATED (Memory Limit Exceeded) <<<
```

여기서 세 가지를 읽을 수 있습니다.

1. **`cached_chunks` 가 cycle 과 1:1 로 같이 오릅니다.** 15번 돌았고 15개가 쌓여 있습니다.
   한 번이라도 비웠다면 이 숫자가 줄어든 구간이 있어야 합니다. 없습니다.
2. **`RSS` 와 `cached_chunks` 가 같이 움직입니다.** `8MB × 15 = 120MB` 에 인터프리터 기본
   사용량 약 9.8MB 를 더하면 129.8MB — 로그의 값과 맞습니다. 누수량이 캐시 크기로 전부 설명됩니다.
3. **종료는 오류가 아니라 정책입니다.** 로그가 `[MemoryGuard]` 라고 자기 이름을 밝히고,
   `to prevent system instability` 라고 이유를 적고 끊습니다.
   스택 트레이스나 `MemoryError` 는 전혀 없습니다.

### 2-3. 종료 코드

`evidence/leak_before/result.txt`

```
ended at  : 2026-11-29 03:45:20
elapsed   : 15s
samples   : 5
exit code : 137
            (128+9 = SIGKILL. MemoryGuard 가 SIGKILL 로 끊었다)

[제한 시간 도달 시점의 프로세스 생존 여부]
죽었음
```

## 3. Root Cause Analysis (원인 분석)

### 3-1. 애플리케이션 결함 — 참조가 남는 캐시

`app/agent_leak_app.py` 의 `run_memory_leak()` 안에 이 코드가 있습니다.

```python
_cache: list[bytearray] = []       # 비우지 않는다

while True:
    _cache.append(bytearray(chunk_mb * 1024 * 1024))
    ...
```

작업 결과를 리스트에 계속 `append` 하면서 한 번도 비우지 않습니다.

파이썬에는 가비지 컬렉터가 있는데도 왜 회수되지 않는가 — 이것이 핵심입니다.
파이썬의 기본 메모리 회수 방식은 **참조 카운팅**입니다. 어떤 객체를 가리키는 이름이
하나도 없어질 때 그 객체를 버립니다. 여기서는 `_cache` 리스트가 모든 `bytearray` 를
계속 가리키고 있습니다. 참조 카운트가 0이 되지 않으므로 **살아 있는 객체**로 취급됩니다.
가비지 컬렉터는 "쓰이지 않는 객체" 가 아니라 "참조가 끊긴 객체" 를 치웁니다.
프로그래머가 보기엔 다시 안 쓸 데이터지만, 인터프리터가 보기엔 멀쩡히 참조되는 데이터입니다.

이것이 관리 언어에서 가장 흔한 누수 모양입니다. 캐시, 로그 버퍼, 이벤트 리스너 목록,
세션 딕셔너리 — 전부 "넣기만 하고 빼는 코드를 안 쓴" 경우에 같은 일이 생깁니다.

`bytearray(n)` 을 쓴 것도 의미가 있습니다. 빈 리스트에 `append` 만 하면 가상 메모리
(`VmSize`) 만 늘고 실제 물리 메모리(`VmRSS`) 는 안 오를 수 있습니다. `bytearray(n)` 은
n 바이트를 0으로 채우므로 커널이 실제 물리 페이지를 할당합니다. 그래서 `PROC_RSS` 가
또박또박 오르는 모습이 관측됩니다.

### 3-2. OS 동작 원리 — 왜 RSS 를 봐야 하는가

리눅스에서 프로세스 메모리는 두 숫자로 봅니다.

| 지표 | 뜻 |
|---|---|
| `VmSize` (VIRT) | 프로세스가 "달라고 한" 주소 공간 총량 |
| `VmRSS` (RES) | 그중 **실제로 물리 메모리에 올라가 있는** 양 |

리눅스는 메모리를 요청받을 때 바로 물리 페이지를 주지 않습니다. 주소 공간만 잡아 두고,
그 주소에 **처음 쓰는 순간** 페이지 폴트를 받아 그때 물리 페이지를 붙입니다.
이것을 요구 페이징(demand paging)이라고 합니다. 그래서 VIRT 는 쉽게 커지지만
RES 는 실제로 건드린 만큼만 커집니다.

메모리 누수를 판단할 때 RES(RSS)를 봐야 하는 이유가 이것입니다. VIRT 가 크다는 것은
"큰 집을 빌렸다" 는 뜻일 뿐이고, RES 가 크다는 것이 "실제로 방을 다 채웠다" 는 뜻입니다.
시스템 메모리를 실제로 잡아먹는 것은 RES 입니다. 그래서 `monitor.sh` 에
`PROC_RSS` 열을 추가했고, 앱도 `/proc/self/status` 의 `VmRSS` 를 읽습니다.

### 3-3. 왜 애플리케이션이 스스로 죽는 쪽이 나은가

이 상태를 그냥 두면 어떻게 되는지가 MemoryGuard 가 존재하는 이유입니다.

누수가 계속되면 물리 메모리가 바닥납니다. 그러면 커널은 순서대로 이렇게 합니다.

1. **페이지 캐시를 버린다.** 파일 읽기 캐시를 비워 메모리를 회수합니다.
   이 순간부터 디스크 I/O 가 느려집니다. 장애의 첫 증상이 "서버 전체가 느려짐" 인 이유입니다.
2. **스왑으로 내보낸다.** 스왑이 있으면 안 쓰는 페이지를 디스크로 보냅니다.
   디스크는 메모리보다 수백~수천 배 느립니다. 스와핑이 시작되면 체감 성능이 급락합니다.
3. **OOM Killer 가 프로세스를 고른다.** 메모리를 많이 쓰는 프로세스를 점수(`oom_score`)로
   골라 SIGKILL 합니다. 이때 **누수 프로세스가 선택될 보장이 없습니다.**
   멀쩡한 DB 나 웹 서버가 먼저 죽을 수 있습니다.

3번이 문제입니다. 범인이 아니라 엉뚱한 프로세스가 죽습니다.
그러면 운영자는 죽은 프로세스의 로그만 보고 원인을 못 찾습니다.
게다가 커널이 죽일 때는 프로세스에게 정리할 틈을 주지 않습니다.

MemoryGuard 는 이 상황이 오기 전에 **자기가 범인임을 로그에 남기고** 자기만 끊습니다.
`Self-terminating process 14 to prevent system instability.` 라는 문구가 그 뜻입니다.
덕분에 (a) 시스템 전체는 살아 있고 (b) 누가 왜 죽었는지 기록이 남습니다.
이 리포트를 쓸 수 있는 것도 그 로그가 남았기 때문입니다.

## 4. Workaround & Verification (조치 및 검증)

### 4-1. 조치 내용

환경변수 `MEMORY_LIMIT` 을 **128MB → 512MB** 로 올렸습니다.

```bash
export MEMORY_LIMIT=512
bash bin/scenario.sh leak after
```

이것은 **임시 조치**입니다. 누수를 멈춘 것이 아니라, 임계치를 올려 죽는 시점을 미룬 것입니다.
그래도 조치로서 의미가 있는 이유는 두 가지입니다.

- **인과를 확정합니다.** 임계치를 올렸을 때 생존 시간이 그만큼 늘어난다면, 죽은 원인이
  `MEMORY_LIMIT` 임계치 초과라는 것이 증명됩니다. 다른 원인(코드 예외, 외부 kill)이었다면
  이 값을 바꿔도 생존 시간이 안 변합니다.
- **누수 속도를 측정할 수 있습니다.** 늘어난 임계치와 늘어난 생존 시간의 비율이
  누수 속도입니다. 이 숫자가 있으면 "운영에서 며칠에 한 번 재시작하면 버틸 수 있나" 를 계산할 수 있습니다.

### 4-2. Before & After 비교

| 항목 | Before (`MEMORY_LIMIT=128`) | After (`MEMORY_LIMIT=512`) | 변화 |
|---|---|---|---|
| 생존 시간 | **15초** | **66초** | **4.4배** |
| 완료한 작업 cycle | 15 | 63 | 4.2배 |
| 종료 시점 RSS | 130MB | 514MB | 4.0배 |
| 관제 샘플 수 | 5 | 11 | — |
| 종료 코드 | 137 (SIGKILL) | 137 (SIGKILL) | 같음 |
| 종료 사유 로그 | `Memory limit exceeded (130MB >= 128MB)` | `Memory limit exceeded (514MB >= 512MB)` | 같은 정책, 다른 임계치 |

After 의 관제 로그 (`evidence/leak_after/monitor.log`) 전체입니다.

```
[2026-11-29 03:45:22] PROCESS:agent_leak_app.py PID:15 PROC_CPU:0.0% PROC_MEM:0.6% PROC_RSS:25.8MB SYS_CPU:1.0% SYS_MEM:9.0% DISK_USED:8% FIREWALL:unknown
[2026-11-29 03:45:28] PROCESS:agent_leak_app.py PID:15 PROC_CPU:0.4% PROC_MEM:1.8% PROC_RSS:73.8MB SYS_CPU:0.5% SYS_MEM:9.7% DISK_USED:8% FIREWALL:unknown
[2026-11-29 03:45:34] PROCESS:agent_leak_app.py PID:15 PROC_CPU:0.2% PROC_MEM:3.1% PROC_RSS:121.8MB SYS_CPU:1.0% SYS_MEM:10.9% DISK_USED:8% FIREWALL:unknown
[2026-11-29 03:45:40] PROCESS:agent_leak_app.py PID:15 PROC_CPU:0.3% PROC_MEM:4.3% PROC_RSS:169.8MB SYS_CPU:0.5% SYS_MEM:12.1% DISK_USED:8% FIREWALL:unknown
[2026-11-29 03:45:46] PROCESS:agent_leak_app.py PID:15 PROC_CPU:0.3% PROC_MEM:5.5% PROC_RSS:217.9MB SYS_CPU:1.0% SYS_MEM:13.3% DISK_USED:8% FIREWALL:unknown
[2026-11-29 03:45:52] PROCESS:agent_leak_app.py PID:15 PROC_CPU:0.4% PROC_MEM:6.8% PROC_RSS:265.9MB SYS_CPU:1.0% SYS_MEM:14.8% DISK_USED:8% FIREWALL:unknown
[2026-11-29 03:45:58] PROCESS:agent_leak_app.py PID:15 PROC_CPU:0.4% PROC_MEM:8.0% PROC_RSS:313.9MB SYS_CPU:1.0% SYS_MEM:15.8% DISK_USED:8% FIREWALL:unknown
[2026-11-29 03:46:04] PROCESS:agent_leak_app.py PID:15 PROC_CPU:0.4% PROC_MEM:9.2% PROC_RSS:361.9MB SYS_CPU:0.5% SYS_MEM:17.2% DISK_USED:8% FIREWALL:unknown
[2026-11-29 03:46:10] PROCESS:agent_leak_app.py PID:15 PROC_CPU:0.4% PROC_MEM:10.4% PROC_RSS:410.0MB SYS_CPU:0.5% SYS_MEM:18.2% DISK_USED:8% FIREWALL:unknown
[2026-11-29 03:46:16] PROCESS:agent_leak_app.py PID:15 PROC_CPU:0.4% PROC_MEM:11.7% PROC_RSS:458.0MB SYS_CPU:0.0% SYS_MEM:19.4% DISK_USED:8% FIREWALL:unknown
[2026-11-29 03:46:22] PROCESS:agent_leak_app.py PID:15 PROC_CPU:0.4% PROC_MEM:12.9% PROC_RSS:506.0MB SYS_CPU:1.0% SYS_MEM:20.7% DISK_USED:8% FIREWALL:unknown
```

읽어 보면 이렇습니다.

- **기울기가 Before 와 똑같습니다.** 6초 간격에 약 48MB — 역시 8MB/초입니다.
  임계치를 올려도 누수 속도는 그대로라는 뜻입니다. **임계치는 증상을 늦출 뿐 원인을 건드리지 않습니다.**
- `PROC_CPU` 는 여전히 0.4% 아래입니다. 66초 내내 CPU 는 한가했습니다.
- `SYS_MEM` 이 9.0% → 20.7% 로 올랐습니다. **누수가 시스템 전체 메모리를 실제로 먹고 있습니다.**
  프로세스 하나의 문제가 시스템 전체 여유 메모리를 줄입니다. 같은 서버에 다른 서비스가 있었다면
  그 서비스도 영향을 받습니다.
- 임계치 4배 → 생존 시간 4.4배. 거의 비례합니다. 계산하면 **누수 속도 약 8MB/초** 입니다.

생존 시간이 임계치에 비례해 늘어났으므로, **종료 원인이 `MEMORY_LIMIT` 임계치 초과라는 것이
확정**되었습니다.

### 4-3. 근본 해결 제안

임시 조치로는 안 됩니다. 8MB/초면 512MB 는 66초, 1GB 는 2분, 16GB 는 34분입니다.
임계치를 아무리 올려도 서버 메모리는 유한하므로 결국 같은 일이 생깁니다.
게다가 임계치를 올리는 만큼 **같은 서버의 다른 서비스가 쓸 메모리가 줄어듭니다.**

우선순위를 매기면 이렇습니다.

1. **캐시에 상한을 둔다.** 가장 적은 변경으로 누수를 유한하게 만듭니다.
   `collections.deque(maxlen=N)` 을 쓰면 N개를 넘을 때 가장 오래된 것이 자동으로 빠집니다.
   메모리 사용량이 `N × chunk` 로 **고정**됩니다. 코드 한 줄 수준의 변경입니다.
2. **다 쓴 데이터를 실제로 버린다.** 작업이 끝난 항목을 `del` 하거나 `pop` 합니다.
   1번이 "넘치면 버린다" 라면 이것은 "필요 없어지면 버린다" 입니다. 설계상 이쪽이 맞습니다.
3. **진짜 캐시가 필요하면 약한 참조를 쓴다.** `weakref.WeakValueDictionary` 는 다른 곳에서
   참조가 끊기면 가비지 컬렉터가 가져갈 수 있게 둡니다. 캐시가 메모리를 붙잡지 않습니다.
4. **누수 자체를 감시 대상에 넣는다.** `monitor.sh` 가 지금 기록하는 `PROC_RSS` 추이에
   "N분 연속 증가" 경보를 걸면, 죽기 전에 알 수 있습니다. 지금은 임계치에 닿는 순간 죽어서
   운영자가 사후에만 압니다.
5. **운영 임시 방편: 주기적 재시작.** 근본 해결까지 시간이 걸린다면, 누수 속도를 근거로
   계산한 주기로 재시작을 걸어 둡니다. 측정된 8MB/초와 할당 가능한 메모리로 주기를 정합니다.
   근본 해결이 아니라는 것을 티켓에 명시해 두어야 합니다.

1번과 2번은 같이 하는 것이 좋습니다. 2번이 설계상 옳지만, 빼먹는 경로가 하나라도 있으면
다시 누수가 됩니다. 1번은 그때도 상한을 보장해 주는 안전망입니다.
