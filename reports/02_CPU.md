# [Bug] CPU 과점유 정책(CpuWorker Threshold)에 의한 프로세스 강제 종료

> 미션 B4-2 장애 분석 리포트 2/3 — CPU Spike / Latency
> 대상: 과정 제공 바이너리 `agent-leak-app-arm64`
> 관측 환경: Ubuntu 22.04 컨테이너 (aarch64, **CPU 2개 할당**, 메모리 상한 1GB)
> 관측 일시: 2026-11-29 04:19~04:21 (컨테이너 시간, UTC)
> 증거 원본: `evidence/cpu_before/`, `evidence/cpu_after/`
> 재현: `MEMORY_LIMIT=512 CPU_MAX_OCCUPY=100 MULTI_THREAD_ENABLE=false bash bin/scenario.sh cpu_before`

## 1. Description (현상 설명)

`CPU_MAX_OCCUPY=100` 으로 실행하면 Boot Sequence 6단계를 통과한 뒤 `CpuWorker` 가
부하를 올리기 시작합니다. 그런데 **약 35초 뒤**

```
2026-11-29 04:20:10,221 [CRITICAL] [CpuWorker] CPU Threshold Violated! (57.370000000000005%).
```

가 찍히며 프로세스가 사라집니다. 셸이 받은 종료 코드는 **143** 입니다.

`143 = 128 + 15` 이고 15번 시그널은 `SIGTERM` 입니다.
OOM 케이스의 `137`(SIGKILL)과 **다른 번호**인 것이 중요합니다. 같은 "자기 종료" 지만
정책이 다릅니다. 이 차이는 3-4 에 적었습니다.

발생 조건:

| 항목 | 값 |
|---|---|
| 실행 계정 | `agent-admin` (uid 1000, non-root) |
| `CPU_MAX_OCCUPY` | **100** (%) |
| `MEMORY_LIMIT` | 512 (메모리 장애가 먼저 터지지 않게 높게) |
| `MULTI_THREAD_ENABLE` | false (데드락이 먼저 터지지 않게) |
| 컨테이너 CPU 할당 | 2개 |

재현율 100% 입니다.

**앱이 시작할 때 미리 경고합니다.** Resource Check 에서:

```
 [ CPU    ] Limit: 100%  		[ WARNING: Recommend Under 50% ]
```

`CPU_MAX_OCCUPY` 의 허용 범위는 10~100 인데, **최댓값 100 을 넣으면 앱이 경고를 냅니다.**
"50 미만을 권장" 한다고 말합니다. 이 숫자가 뒤에서 중요해집니다 (3-2).

### 이 장애의 조치 방향이 다른 두 장애와 반대입니다

| 장애 | 더 안전해지는 방향 |
|---|---|
| OOM | `MEMORY_LIMIT` 을 **올린다** |
| **CPU** | `CPU_MAX_OCCUPY` 를 **내린다** |
| 데드락 | `MULTI_THREAD_ENABLE` 을 끈다 |

`CPU_MAX_OCCUPY` 는 "이 선을 넘으면 경보" 하는 임계치가 아니라
**`CpuWorker` 가 끌어올릴 목표 부하**입니다. 값을 올리면 워커가 더 높은 부하까지
올라가려 하다가 보호 정책에 걸립니다. 이름만 보고 "높게 두면 여유가 생긴다" 고
판단하면 거꾸로 갑니다.

## 2. Evidence & Logs (증거 자료)

### 2-1. 프로그램 실행 로그 — 부하가 계단식으로 올라간다

`evidence/cpu_before/app.log` 의 `CpuWorker` 부분 전체입니다.

```
2026-11-29 04:19:35,726 [INFO] [CpuWorker] Started. Maximum CPU Limit: 100%
2026-11-29 04:19:35,727 [INFO] [CpuWorker] Current Load: 5.00%
2026-11-29 04:19:38,849 [INFO] [CpuWorker] Current Load: 11.72%
2026-11-29 04:19:41,978 [INFO] [CpuWorker] Current Load: 11.81%
2026-11-29 04:19:45,105 [INFO] [CpuWorker] Current Load: 16.97%
2026-11-29 04:19:48,223 [INFO] [CpuWorker] Current Load: 23.94%
2026-11-29 04:19:51,353 [INFO] [CpuWorker] Current Load: 28.77%
2026-11-29 04:19:54,483 [INFO] [CpuWorker] Current Load: 32.95%
2026-11-29 04:19:57,609 [INFO] [CpuWorker] Current Load: 39.33%
2026-11-29 04:20:00,736 [INFO] [CpuWorker] Current Load: 47.56%
2026-11-29 04:20:03,863 [INFO] [CpuWorker] Current Load: 47.91%
2026-11-29 04:20:06,990 [INFO] [CpuWorker] Current Load: 48.41%
2026-11-29 04:20:10,118 [INFO] [CpuWorker] Current Load: 57.37%
2026-11-29 04:20:10,221 [CRITICAL] [CpuWorker] CPU Threshold Violated! (57.370000000000005%).
```

읽을 수 있는 것:

1. **3초 간격으로 한 줄씩** 찍습니다. 일정한 주기로 자기 부하를 보고합니다.
2. **단조 증가합니다.** 5 → 11.7 → 11.8 → 17 → 24 → 29 → 33 → 39 → 47.6 → 47.9 → 48.4 → 57.4.
   중간에 내려간 적이 한 번도 없습니다.
3. **47~48% 구간에서 세 번 머뭅니다.** `47.56` → `47.91` → `48.41` 로 거의 안 올라갑니다.
   그러다 다음 샘플에서 `57.37` 로 한 번에 9%p 뜁니다.
4. **죽은 값이 57.37% 입니다.** 설정한 `CPU_MAX_OCCUPY=100` 에 한참 못 미칩니다.

4번이 이 리포트의 핵심 질문입니다. **100% 를 허용했는데 왜 57% 에서 죽는가.**

### 2-2. 관제 데이터는 과점유를 보여주지 않는다

여기서 중요한 불일치가 나옵니다. `evidence/cpu_before/monitor.log` 전체입니다.

```
[2026-11-29 04:19:35] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:1.0% PROC_MEM:0.4% PROC_RSS:16.3MB SYS_CPU:1.0% SYS_MEM:9.1% DISK_USED:8% FIREWALL:unknown
[2026-11-29 04:19:41] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:0.5% PROC_MEM:0.4% PROC_RSS:16.3MB SYS_CPU:0.0% SYS_MEM:8.5% DISK_USED:8% FIREWALL:unknown
[2026-11-29 04:19:47] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:0.5% PROC_MEM:0.4% PROC_RSS:16.3MB SYS_CPU:0.5% SYS_MEM:8.2% DISK_USED:8% FIREWALL:unknown
[2026-11-29 04:19:53] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:0.6% PROC_MEM:0.4% PROC_RSS:16.3MB SYS_CPU:0.5% SYS_MEM:8.1% DISK_USED:8% FIREWALL:unknown
[2026-11-29 04:20:00] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:0.7% PROC_MEM:0.4% PROC_RSS:16.3MB SYS_CPU:0.5% SYS_MEM:8.0% DISK_USED:8% FIREWALL:unknown
[2026-11-29 04:20:06] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:0.8% PROC_MEM:0.4% PROC_RSS:16.3MB SYS_CPU:0.5% SYS_MEM:8.0% DISK_USED:8% FIREWALL:unknown
```

`top -b -n2` 의 두 번째 묶음(= 직전 1초 구간의 순간값)도 봤습니다.
`evidence/cpu_before/top.txt` 의 마지막 샘플입니다.

```
top - 04:20:07 up 11 min,  0 users,  load average: 0.00, 0.00, 0.00
Tasks:   1 total,   0 running,   1 sleeping,   0 stopped,   0 zombie
%Cpu(s):  0.0 us,  0.0 sy,  2.5 ni, 97.5 id,  0.0 wa,  0.0 hi,  0.0 si,  0.0 st
MiB Mem :   3904.8 total,   3292.7 free,    175.0 used,    437.0 buff/cache
MiB Swap:      0.0 total,      0.0 free,      0.0 used.   3593.0 avail Mem

    PID USER      PR  NI    VIRT    RES    SHR S  %CPU  %MEM     TIME+ COMMAND
     24 agent-a+  30  10   23096  16724   8388 S   5.0   0.4   0:00.34 agent-l+
```

같은 시각(04:20:06~07)의 세 숫자를 나란히 놓습니다.

| 출처 | 값 |
|---|---|
| **앱이 보고한 `Current Load`** | **48.41%** |
| `monitor.sh` 의 `PROC_CPU` (`ps` 기준) | **0.8%** |
| `top` 의 프로세스 `%CPU` (순간값) | **5.0%** |
| `top` 의 시스템 `%Cpu(s)` | **97.5 id** (거의 전부 유휴) |
| 프로세스 상태 `S` | **S** (Sleeping — Running 아님) |
| `load average` | **0.00, 0.00, 0.00** |

**앱은 48% 라고 말하는데 OS 는 1% 도 안 쓴다고 말합니다.**

이것이 이 장애의 가장 중요한 관측입니다. `CpuWorker` 가 보고하는 `Current Load` 는
**실제 CPU 사용량이 아닙니다.** 프로세스는 거의 자고 있습니다 (`S`, `TIME+ 0:00.34` —
35초 동안 누적 CPU 시간이 0.34초입니다).

`TIME+ 0:00.34` 를 다시 보십시오. 35초 실행에 CPU 시간 0.34초면 평균 약 1% 입니다.
진짜로 48% 를 쓰고 있었다면 `TIME+` 가 17초쯤 되어야 합니다.

**`PR 30 / NI 10` 도 맞춰 봐야 합니다.** 앱이 부팅 직후 이렇게 찍었습니다.

```
2026-11-29 04:19:33,714 [INFO] [SafetyGuard] Process priority lowered (nice=10).
```

`ps` 의 `NI 10` 과 `top` 의 `%Cpu(s) 2.5 ni` 가 이 로그를 뒷받침합니다.
앱이 스스로 우선순위를 낮췄고, 그래서 쓰는 CPU 가 `ni`(nice 된 몫)로 집계됩니다.

### 2-3. CPU_MAX_OCCUPY 를 낮추면 올라가지 않고 오르내린다

`evidence/cpu_after/app.log` (`CPU_MAX_OCCUPY=10`) 의 `CpuWorker` 부분입니다.

```
2026-11-29 04:20:46,080 [INFO] [CpuWorker] Current Load: 5.00%
2026-11-29 04:20:49,209 [INFO] [CpuWorker] Current Load: 7.06%
2026-11-29 04:20:51,326 [INFO] [CpuWorker] Peak reached (10.00%). Starting cooldown...
2026-11-29 04:20:52,334 [INFO] [CpuWorker] Current Load: 10.00%
2026-11-29 04:20:54,451 [INFO] [CpuWorker] Cooldown complete (5.00%). Resuming load increase...
2026-11-29 04:20:55,459 [INFO] [CpuWorker] Current Load: 5.00%
2026-11-29 04:20:57,578 [INFO] [CpuWorker] Peak reached (10.00%). Starting cooldown...
2026-11-29 04:20:58,584 [INFO] [CpuWorker] Current Load: 10.00%
```

`Before` 에는 없던 두 줄이 나옵니다.

```
[CpuWorker] Peak reached (10.00%). Starting cooldown...
[CpuWorker] Cooldown complete (5.00%). Resuming load increase...
```

**`CPU_MAX_OCCUPY` 에 도달하면 스스로 식힙니다.** 10% 에 닿으면 쿨다운을 시작해 5% 까지
내려가고, 다 식으면 다시 올립니다. 5% ↔ 10% 사이를 오르내리며 안정적으로 돕니다.

`Before` (`=100`) 에서는 이 `Peak reached` 가 **한 번도 안 나왔습니다.** 100% 에 닿기 전에
57% 에서 보호 정책에 걸려 죽었기 때문입니다.

관제 쪽 수치는 Before 와 비슷합니다 — `PROC_CPU` 가 1.0 → 0.8 → 0.6 → 0.5 → 0.5 → 0.5%.
실제 CPU 사용량은 어느 쪽이든 1% 미만입니다.

### 2-4. 종료 코드와 생존 시간

`evidence/cpu_before/result.txt`

```
elapsed   : 37s
samples   : 6
exit code : 143
            (128+15 = SIGTERM)

[제한 시간 도달 시점의 프로세스 생존 여부]
죽었음
```

`evidence/cpu_after/result.txt`

```
elapsed   : 49s
samples   : 6
exit code : -
            (제한 시간까지 종료되지 않았다)

[제한 시간 도달 시점의 프로세스 생존 여부]
살아 있음 (bootloader 20 / worker 24)
```

## 3. Root Cause Analysis (원인 분석)

### 3-1. `CPU_MAX_OCCUPY` 는 임계치가 아니라 목표치다

2-3 의 `Peak reached (10.00%)` 가 결정적입니다. 워커는 `CPU_MAX_OCCUPY` 에 **도달하려고**
부하를 올리고, 도달하면 식힙니다. 즉 이 값은

- "이 선을 넘으면 위험하다" 는 **경보 기준**이 아니고
- "여기까지 올려라" 는 **동작 목표**입니다

그래서 값을 올리면 워커가 더 높은 부하까지 올라가려 합니다.
`=10` 이면 10% 에서 멈추고 식힙니다. `=100` 이면 100% 를 향해 계속 올라갑니다.

Resource Check 의 경고가 이것을 말하고 있었습니다.

```
 [ CPU    ] Limit: 100%  		[ WARNING: Recommend Under 50% ]
```

**"50 미만을 권장" = "50 이상으로 두면 보호 정책에 걸린다"** 는 뜻입니다.

### 3-2. 죽는 선은 약 50% 로 보인다

관측값을 모으면 이렇습니다.

| `CPU_MAX_OCCUPY` | 워커가 올라간 최고 보고값 | 결과 |
|---|---|---|
| 10 | 10.00% (Peak reached 후 쿨다운 반복) | 생존 |
| 100 | **57.37%** | **CPU Threshold Violated → SIGTERM** |

그리고 `=100` 일 때의 부하 상승 궤적을 보면 **47.56 → 47.91 → 48.41** 로 48% 부근에서
세 샘플을 머뭅니다. 그 다음 샘플에서 57.37 로 뛰면서 바로 죽습니다.

이 모양은 "약 50% 근처에 보이지 않는 선이 있고, 워커가 그 선을 넘기면 정책이 발동한다"
로 읽힙니다. Resource Check 의 `Recommend Under 50%` 와도 맞습니다.

**다만 정확한 판정식은 확인하지 못했습니다.** 다음 두 가지를 구별할 증거가 없습니다.

- (A) 50% 라는 고정 상한이 있고 `CPU_MAX_OCCUPY` 와 무관하게 적용된다
- (B) `CPU_MAX_OCCUPY` 가 50 이상일 때만 별도 상한이 켜진다

구별하려면 `CPU_MAX_OCCUPY=40`, `=60`, `=80` 으로 각각 돌려서 죽는 지점을 봐야 합니다.
과제 제약(디컴파일·리버스 엔지니어링 금지)에 따라 바이너리 내부는 보지 않았고,
**실행해서 관측한 범위에서만 추론했습니다.**

### 3-3. 그래서 이 장애는 무엇인가 — 실제 CPU 과점유는 아니다

2-2 가 보여준 것을 정리하면 이렇습니다.

| | 앱이 말하는 것 | OS 가 말하는 것 |
|---|---|---|
| 부하 | 48~57% | 0.5~5% |
| 프로세스 상태 | (과점유) | `S` = Sleeping |
| 누적 CPU 시간 | — | 35초에 0.34초 |
| 시스템 유휴 | — | 97.5% |

**실제로 CPU 를 태우고 있지 않습니다.** 앱이 내부적으로 "지금 부하가 N%" 라는 값을
계산해 보고하고, 자기 보호 정책이 그 값을 보고 종료를 결정합니다.

이것은 모의 장애 환경에서 흔한 설계입니다. 진짜로 CPU 를 100% 태우면 실습 환경 전체가
느려지고 다른 학습자에게 영향이 갑니다. `SafetyGuard` 가 nice 를 10 으로 낮춘 것도
같은 맥락입니다 — 실제 부하를 내더라도 다른 프로세스를 방해하지 않게 합니다.

**운영 관점에서 중요한 교훈이 여기 있습니다.**

"애플리케이션이 보고하는 지표" 와 "OS 가 측정하는 지표" 가 다를 수 있습니다.
어느 쪽이 맞는가는 상황에 따라 다릅니다.

- 실제 자원 소모를 알고 싶으면 **OS 쪽**을 봐야 합니다 (`ps`, `top`, `/proc`).
  이번처럼 앱이 48% 라고 해도 실제로는 1% 일 수 있습니다.
- 애플리케이션이 **어떤 판단으로 움직일지**를 알고 싶으면 **앱 쪽**을 봐야 합니다.
  이번 종료는 앱의 자체 수치가 원인입니다. OS 지표만 보면 "멀쩡한데 왜 죽었지" 가 됩니다.

실제 장애 대응에서 이 구별을 못 하면 엉뚱한 곳을 봅니다.
예를 들어 애플리케이션이 자체 커넥션 풀 사용률을 보고 스스로 요청을 거절하는데,
서버 CPU/메모리는 멀쩡한 경우가 그렇습니다. 관제 대시보드는 초록불인데 서비스는
503 을 뱉습니다. **두 지표를 같이 봐야 합니다.**

그래서 `monitor.sh` 의 관제 로그와 앱 로그를 **같은 시각으로 맞춰 보는 것**이
이 미션의 핵심 작업이었습니다. 한쪽만으로는 설명이 안 됩니다.

### 3-4. 왜 SIGKILL 이 아니고 SIGTERM 인가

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

실제로 이번 로그는 `CRITICAL` 한 줄을 남기고 끝났습니다. SIGKILL 이었다면 그 줄조차
버퍼에 남아 사라졌을 수 있습니다.

### 3-5. 참고 — 진짜 CPU 과점유라면 어떻게 보이는가

이번 앱은 실제로 CPU 를 태우지 않았지만, 실제 과점유의 모양은 알아 둘 필요가 있습니다.
(아래는 이번 관측이 아니라 일반적인 설명입니다.)

진짜 스핀 루프가 있으면 `top` 에서 이렇게 보입니다.

- 프로세스 `%CPU` 가 100% (코어 하나를 꽉 채움), 상태 `R` = Running
- 시스템 `%Cpu(s)` 의 `id` 가 떨어진다. 코어 2개면 한 개가 죽으니 약 50% 로
- `load average` 가 올라간다
- `TIME+` 가 경과 시간과 거의 같은 속도로 증가한다

그리고 시스템 전체가 느려지는 이유는 이렇습니다.

1. **대기 시간이 늘어난다.** 리눅스 CFS 는 실행 가능한 프로세스에 CPU 를 공평히 나눕니다.
   절대 자지 않는 프로세스가 하나 끼면 다른 프로세스들의 몫이 줄어듭니다.
   처리량은 그대로인데 **응답이 느려지는** 모양입니다.
2. **컨텍스트 스위치 비용.** 갈아 끼울 때마다 **CPU 캐시가 무효화**됩니다.
   스핀 루프가 캐시를 자기 데이터로 채워 놓으면 다음 프로세스는 캐시 미스부터 시작합니다.
3. **발열과 클럭 하강.** 코어가 100% 로 계속 돌면 온도가 올라가고 클럭이 떨어집니다
   (thermal throttling). **나머지 코어의 성능까지** 낮아집니다.

## 4. Workaround & Verification (조치 및 검증)

### 4-1. 조치 내용

환경변수 `CPU_MAX_OCCUPY` 를 **100 → 10** 으로 **내렸습니다.**

```bash
MEMORY_LIMIT=512 CPU_MAX_OCCUPY=10 MULTI_THREAD_ENABLE=false bash bin/scenario.sh cpu_after
```

**올리는 것이 아니라 내리는 것**입니다. 3-1 에서 본 것처럼 이 값은 워커가 끌어올릴
목표 부하이기 때문입니다. 올리면 더 높은 부하를 향해 올라가다가 보호 정책에 걸립니다.

Resource Check 의 `Recommend Under 50%` 를 그대로 따른 조치입니다.

### 4-2. Before & After 비교

| 항목 | Before (`CPU_MAX_OCCUPY=100`) | After (`CPU_MAX_OCCUPY=10`) |
|---|---|---|
| 결과 | **37초에 강제 종료** | **49초 생존 (제한 시간 도달)** |
| 종료 코드 | **143 (SIGTERM)** | 종료 안 됨 |
| Resource Check | `[ WARNING: Recommend Under 50% ]` | `[ OK ]` |
| 워커 최고 보고 부하 | **57.37%** | 10.00% |
| `Peak reached` / `cooldown` 로그 | **없음** (도달 전에 죽음) | **있음** (반복) |
| `CRITICAL` 로그 | `CPU Threshold Violated!` | 없음 |
| 실측 `PROC_CPU` | 0.5 ~ 1.0% | 0.5 ~ 1.0% |
| 실측 `PROC_RSS` | 16.3MB 고정 | 16.3 → 366.6MB |

읽을 점이 세 개 있습니다.

**1. 실측 CPU 는 Before/After 가 같습니다.** 둘 다 1% 미만입니다.
바뀐 것은 **앱의 자체 보고값과 그에 따른 종료 판단**뿐입니다. 3-3 의 내용이
Before/After 비교에서도 그대로 확인됩니다.

**2. `Peak reached` 로그의 유무가 가장 명확한 차이입니다.**
After 에는 있고 Before 에는 없습니다. "목표에 도달해서 식혔다" 와
"목표로 가는 중에 죽었다" 의 차이입니다.

**3. After 의 `PROC_RSS` 가 366.6MB 까지 올라갑니다.** 이건 CPU 와 무관합니다.
`MemoryWorker` 가 계속 돌고 있어서입니다 (`MEMORY_LIMIT=512` 라 아직 안 죽음).
**CPU 를 고쳐도 메모리 누수는 그대로 남아 있다**는 뜻입니다.
장애 하나를 막아도 다른 장애가 진행 중일 수 있습니다.

### 4-3. 이 조치는 근본 해결이 아닙니다

`CPU_MAX_OCCUPY` 를 내리면 워커가 낮은 부하에서만 돌므로 보호 정책에 안 걸립니다.
하지만 그것은 **일을 덜 하게 만든 것**입니다.

이 값이 "이만큼의 처리량을 내겠다" 는 설정이라면, 10 으로 내린 것은
**처리 능력을 10분의 1로 줄인 것**입니다. 장애는 사라졌지만 서비스는 느려졌습니다.
운영에서는 이걸 "해결" 이라고 부르지 않습니다.

### 4-4. 근본 해결 제안

우선순위 순입니다.

**1. 보호 정책의 상한과 설정 범위를 맞춘다.**
가장 먼저 고칠 것은 코드가 아니라 **설정 체계의 모순**입니다.
`CPU_MAX_OCCUPY` 의 허용 범위가 10~100 인데, 50 이상을 넣으면 앱이 스스로 죽습니다.
**넣을 수 있는 값의 절반이 사실상 쓸 수 없는 값**입니다.

- 허용 범위를 10~50 으로 좁히거나
- 50 이상을 넣으면 Boot Sequence 에서 `[FAIL]` 로 거부하거나
- 상한을 `CPU_MAX_OCCUPY` 와 연동시켜 "목표치까지는 죽지 않게" 바꿔야 합니다

지금은 Resource Check 의 `WARNING` 만 띄우고 실행을 허용합니다. 경고를 읽지 않으면
"허용된 값을 넣었는데 죽는다" 는 경험을 하게 됩니다. 이번 Before 가 정확히 그 경우입니다.

**2. 보고 지표와 실측 지표를 같이 남긴다.**
3-3 의 문제입니다. 앱이 48% 라고 말할 때 OS 는 1% 라고 말합니다.
앱 로그에 **자체 계산값과 실측값을 나란히** 찍으면 이 혼란이 없어집니다.

```
[CpuWorker] Current Load: 48.41%  (measured: 0.8%, nice=10)
```

운영자가 로그만 보고 "이건 실제 CPU 가 아니다" 를 알 수 있습니다.

**3. 종료 전에 진단 정보를 남긴다.**
SIGTERM 으로 끊는 이유가 정리할 틈을 주는 것인데(3-4), 지금은 `CRITICAL` 한 줄만
남깁니다. 종료 직전에 이런 것들을 남기면 다음 분석이 쉬워집니다.

- 최근 N개 샘플의 부하 추이
- 어떤 작업을 처리하던 중이었는지
- 실측 CPU 시간 (`/proc/self/stat`)

**4. 부하를 OS 레벨로 가둔다.**
애플리케이션을 못 고치는 상황이면 울타리를 칩니다.

- `cgroup` 의 `cpu.max` 로 **하드 상한**을 건다 → 아무리 돌아도 정해진 몫만 쓴다
- `systemd` 서비스면 `CPUQuota=50%` 한 줄
- `nice` / `renice` 로 우선순위를 낮춘다 (이 앱은 이미 `SafetyGuard` 가 nice=10 을 함)

이 방법은 과점유를 **못 하게** 막습니다. `CPU_MAX_OCCUPY` 처럼 "목표를 낮추는" 게 아니라
"천장을 두는" 것이라 근본 해결 전까지 시스템을 지키는 가장 확실한 수단입니다.

**5. 관제에 "앱 로그의 CRITICAL" 을 넣는다.**
이번 종료는 관제 수치로는 **전혀 예측할 수 없었습니다.** `PROC_CPU` 가 0.5~0.8% 로
평온하다가 갑자기 프로세스가 사라집니다. `monitor.sh` 가 앱 로그에서
`CRITICAL` / `WARNING` 을 긁어 경보로 올리면, 자원 수치와 무관한 자기 종료도 잡힙니다.
