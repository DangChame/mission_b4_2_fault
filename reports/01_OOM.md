# [Bug] 메모리 보호 정책(MemoryGuard)에 의한 프로세스 강제 종료 — 실행 21초 후

> 미션 B4-2 장애 분석 리포트 1/3 — Memory Leak / OOM
> 대상: 과정 제공 바이너리 `agent-leak-app-arm64`
> 관측 환경: Ubuntu 22.04 컨테이너 (aarch64, CPU 2개, 메모리 상한 1GB)
> 관측 일시: 2026-11-29 04:17~04:19 (컨테이너 시간, UTC)
> 증거 원본: `evidence/oom_before/`, `evidence/oom_after/`, `evidence/threshold_study/`
> 재현: `MEMORY_LIMIT=128 CPU_MAX_OCCUPY=10 MULTI_THREAD_ENABLE=false bash bin/scenario.sh oom_before`

## 1. Description (현상 설명)

`MEMORY_LIMIT=128` 로 실행하면 Boot Sequence 6단계를 모두 통과하고 `MemoryWorker` 가
작업을 시작합니다. 그런데 **약 21초 뒤**

```
2026-11-29 04:17:25,418 [CRITICAL] [MemoryGuard] Memory limit exceeded (150MB >= 128MB) / (Recommend Over 256MB)
2026-11-29 04:17:25,418 [CRITICAL] [MemoryGuard] Self-terminating process 24 to prevent system instability.
```

가 찍히며 프로세스가 사라집니다. 셸이 받은 종료 코드는 **137** 입니다.

`137 = 128 + 9` 이고 9번 시그널은 `SIGKILL` 입니다. 즉 애플리케이션이 **스스로를 SIGKILL 로
끊었습니다.** 외부에서 누가 죽인 것도 아니고, 커널 OOM Killer 가 개입한 것도 아닙니다.
로그가 `Self-terminating` 이라고 직접 말하고 있습니다.

발생 조건:

| 항목 | 값 |
|---|---|
| 실행 계정 | `agent-admin` (uid 1000, non-root) |
| `MEMORY_LIMIT` | **128** (MB) |
| `CPU_MAX_OCCUPY` | 10 (CPU 장애가 먼저 터지지 않게 낮게) |
| `MULTI_THREAD_ENABLE` | false (데드락이 먼저 터지지 않게) |

재현율 100% 입니다.

**앱이 시작할 때 미리 경고합니다.** Resource Check 에서:

```
 [ MEMORY ] Limit: 128MB 		[ WARNING: Recommend Over 256MB ]
 [ CPU    ] Limit: 10%  		[ OK ]
 [ THREAD ] Concurrency: False 		[ OK ]
--------------------------------------------------
 >>> SYSTEM STATUS: STABLE. STARTING WORKLOAD MONITORING...
```

메모리만 `WARNING` 이고 "256MB 를 넘기길 권장" 한다고 말합니다.
이 **256** 이라는 숫자가 이 리포트에서 가장 중요해집니다 (3-3).

## 2. Evidence & Logs (증거 자료)

### 2-1. 프로그램 실행 로그 — 25MB 씩 또박또박 올라간다

`evidence/oom_before/app.log` 의 `MemoryWorker` 부분 전체입니다.

```
2026-11-29 04:17:10,306 [INFO] [MemoryWorker] Current Heap: 25MB
2026-11-29 04:17:13,333 [INFO] [MemoryWorker] Current Heap: 50MB
2026-11-29 04:17:16,360 [INFO] [MemoryWorker] Current Heap: 75MB
2026-11-29 04:17:19,372 [INFO] [MemoryWorker] Current Heap: 100MB
2026-11-29 04:17:22,397 [INFO] [MemoryWorker] Current Heap: 125MB
2026-11-29 04:17:25,418 [INFO] [MemoryWorker] Current Heap: 150MB
2026-11-29 04:17:25,418 [CRITICAL] [MemoryGuard] Memory limit exceeded (150MB >= 128MB) / (Recommend Over 256MB)
2026-11-29 04:17:25,418 [CRITICAL] [MemoryGuard] Self-terminating process 24 to prevent system instability.
```

읽을 수 있는 것:

1. **3초마다 정확히 25MB** 씩 늘어납니다. 10.3 → 13.3 → 16.4 → 19.4 → 22.4 → 25.4초.
   간격이 흔들리지 않습니다. 즉 **누수 속도가 약 8.3MB/초** 입니다.
2. **한 번도 줄어들지 않습니다.** 125 → 150 까지 단조 증가입니다.
   중간에 해제했다면 숫자가 내려간 구간이 있어야 합니다.
3. **종료는 오류가 아니라 정책입니다.** `[MemoryGuard]` 가 자기 이름을 밝히고,
   `to prevent system instability` 라고 이유를 적고 끊습니다.
   스택 트레이스나 `MemoryError` 는 전혀 없습니다.
4. **판정식이 로그에 그대로 적혀 있습니다.** `(150MB >= 128MB)` — 추론할 필요가 없습니다.
   125MB 일 때는 128 을 넘지 않아 살아남았고, 다음 샘플 150MB 에서 넘어 죽었습니다.
5. **앱이 자기 PID 를 찍어 줍니다.** `Self-terminating process 24`.
   이 숫자는 2-3 에서 관제 대상 검증에 쓰입니다.

### 2-2. monitor.sh 관제 로그 — 메모리만 오르고 CPU 는 가만히 있다

`bin/monitor.sh` 를 5초마다 돌려 수집한 결과입니다. `evidence/oom_before/monitor.log`

```
[2026-11-29 04:17:09] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:2.0% PROC_MEM:0.4% PROC_RSS:16.3MB  SYS_CPU:0.0% SYS_MEM:7.8%  DISK_USED:8% FIREWALL:unknown
[2026-11-29 04:17:14] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:0.5% PROC_MEM:1.6% PROC_RSS:66.3MB  SYS_CPU:0.0% SYS_MEM:9.0%  DISK_USED:8% FIREWALL:unknown
[2026-11-29 04:17:20] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:0.3% PROC_MEM:2.9% PROC_RSS:116.3MB SYS_CPU:1.0% SYS_MEM:10.4% DISK_USED:8% FIREWALL:unknown
[2026-11-29 04:17:25] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:0.2% PROC_MEM:3.6% PROC_RSS:141.3MB SYS_CPU:1.0% SYS_MEM:11.0% DISK_USED:8% FIREWALL:unknown
```

**무엇이 오르고 무엇이 안 오르는가** 가 핵심입니다.

| 지표 | 처음 | 마지막 | 변화 |
|---|---|---|---|
| `PROC_RSS` (프로세스 물리 메모리) | 16.3MB | 141.3MB | **+125.0MB, 약 8.7배** |
| `PROC_MEM` (프로세스 메모리 점유율) | 0.4% | 3.6% | +3.2%p |
| `SYS_MEM` (시스템 전체 메모리) | 7.8% | 11.0% | **+3.2%p** |
| `PROC_CPU` (프로세스 CPU) | 2.0% | 0.2% | **오히려 내려감** |
| `SYS_CPU` (시스템 전체 CPU) | 0.0% | 1.0% | 거의 없음 |
| `DISK_USED` | 8% | 8% | 변화 없음 |

**메모리만 오르고 CPU 와 디스크는 가만히 있습니다.** 이것이 CPU 과점유 장애와 구별되는
가장 중요한 증거입니다. 계산량이 많아서 느려진 게 아니라, 쓰고 안 버리는 것이 쌓이는 중입니다.

`PROC_CPU` 가 **내려간다**는 점도 눈여겨볼 만합니다. 첫 샘플 2.0% 는 기동 직후 초기화
비용이고, 그 뒤로는 3초마다 메모리 한 덩어리 할당하는 것 말고는 하는 일이 없습니다.

**앱이 말한 숫자와 관제가 측정한 숫자를 맞춰 봅니다.**

| 시각 | 앱이 보고한 Heap | 관제가 측정한 `PROC_RSS` | 차이 |
|---|---|---|---|
| 04:17:14 | 50MB | 66.3MB | +16.3MB |
| 04:17:20 | 100MB | 116.3MB | +16.3MB |
| 04:17:25 | 125MB | 141.3MB | +16.3MB |

**차이가 정확히 16.3MB 로 일정합니다.** 그리고 첫 샘플의 `PROC_RSS` 가 16.3MB 입니다.
즉 16.3MB 는 인터프리터와 런타임이 쓰는 기본값이고, 그 위에 앱이 말한 Heap 이 그대로 얹힙니다.

**두 지표가 서로를 검증합니다.** 앱의 자체 보고값이 실제 물리 메모리와 일치하므로,
이 경우 앱 로그를 믿을 수 있습니다.
(CPU 리포트에서는 정반대입니다 — 앱이 48% 라고 할 때 OS 는 1% 라고 말합니다.
`reports/02_CPU.md` §3-3 참고. 지표를 맹목적으로 믿으면 안 되고 교차 확인해야 합니다.)

### 2-3. 감시 대상을 잘못 고르면 이 증거가 전부 사라진다

제공 바이너리는 PyInstaller 번들이라 프로세스가 **두 개**입니다.
`evidence/oom_before/proc.txt`

```
bootloader PID : 20
worker PID     : 24   <- 관제 대상

[ps -ef | grep agent-leak-app]
agent-a+      20       1  3 04:17 ?        00:00:00 /work/vendor/agent-leak-app-arm64
agent-a+      24      20  0 04:17 ?        00:00:00 /work/vendor/agent-leak-app-arm64

[부모/자식 RSS 비교]
  bootloader VmRSS:	    1548 kB
  worker     VmRSS:	   16676 kB
```

셸이 받는 PID(`$!`)는 **부모(부트로더)** 입니다. 부모의 RSS 는 **1.5MB 에 고정**입니다.

부모를 감시하면 관제 로그가 이렇게 나옵니다 — RSS 1.5MB, CPU 0%, 처음부터 끝까지 변화 없음.
**메모리 누수가 하나도 안 보입니다.** 2-2 의 표가 통째로 사라집니다.

그래서 `monitor.sh` 의 `find_app_pid()` 를 "같은 이름 후보 중 자손이 없는 것(= 잎)을 고른다"
로 고쳤습니다. 부모는 자식을 가지고 있으니 탈락하고 실제 워커가 선택됩니다.

**제대로 골랐는지는 앱이 알려 줍니다.**

```
[CRITICAL] [MemoryGuard] Self-terminating process 24 to prevent system instability.
```

앱이 말한 `24` 와 `monitor.sh` 가 기록한 `PID:24` 가 같습니다. 교차 검증 완료입니다.

### 2-4. 종료 코드

`evidence/oom_before/result.txt`

```
elapsed   : 21s
samples   : 4
exit code : 137
            (128+9 = SIGKILL)

[제한 시간 도달 시점의 프로세스 생존 여부]
죽었음
```

## 3. Root Cause Analysis (원인 분석)

### 3-1. 애플리케이션이 메모리를 해제하지 않고 쌓는다

`MemoryWorker` 가 3초마다 25MB 를 할당하고 해제하지 않습니다.
2-1 의 로그가 단조 증가로 그것을 보여주고, 2-2 의 `PROC_RSS` 가 실제 물리 메모리로 확인해 줍니다.

바이너리 내부는 보지 않았습니다(과제 제약: 디컴파일·리버스 엔지니어링 금지).
그래서 **코드 수준의 원인은 추론**입니다. 다만 관측된 모양이 가리키는 바는 분명합니다.

- **증가가 선형이고 간격이 일정합니다.** 특정 입력에 반응한 일시적 급증이 아니라,
  정상 동작이 반복될 때마다 일정량이 쌓이는 모양입니다.
- **양이 딱 떨어집니다** (25MB × n). 작업 단위마다 고정 크기 버퍼를 만들고
  참조를 놓지 않는 구조로 보입니다.
- 실무에서 이 모양이 나오는 전형적 경로: 캐시/로그 버퍼/이벤트 리스너 목록/세션 딕셔너리에
  **넣기만 하고 빼는 코드를 안 쓴** 경우입니다.

파이썬 계열이라면 가비지 컬렉터가 있어도 회수되지 않습니다.
파이썬의 기본 회수 방식은 **참조 카운팅**이라, 어떤 객체를 가리키는 이름이 하나라도 남아
있으면 살아 있는 객체로 봅니다. 가비지 컬렉터는 "쓰이지 않는 객체" 가 아니라
"참조가 끊긴 객체" 를 치웁니다. 프로그래머가 보기엔 다시 안 쓸 데이터지만,
인터프리터가 보기엔 멀쩡히 참조되는 데이터입니다.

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
`PROC_RSS` 열을 추가했습니다.

이번 관측에서 `SYS_MEM` 이 7.8% → 11.0% 로 오른 것이 그 증거입니다.
**프로세스 하나의 누수가 시스템 전체 여유 메모리를 실제로 줄입니다.**
같은 서버에 다른 서비스가 있었다면 그 서비스도 영향을 받습니다.

### 3-3. 핵심 발견 — MemoryGuard 는 MEMORY_LIMIT ≤ 256 일 때만 발동한다

`oom_after` (`MEMORY_LIMIT=512`) 를 돌렸을 때 설명이 안 되는 일이 생겼습니다.

```
2026-11-29 04:18:27,205 [INFO] [MemoryWorker] Current Heap: 475MB
2026-11-29 04:18:30,231 [INFO] [MemoryWorker] Current Heap: 500MB
2026-11-29 04:18:33,261 [INFO] [MemoryWorker] Current Heap: 525MB
2026-11-29 04:18:38,304 [INFO] [MemoryWorker] Current Heap: 25MB
2026-11-29 04:18:41,337 [INFO] [MemoryWorker] Current Heap: 50MB
```

`04:18:33` 의 525MB 다음 줄이 `04:18:38` 의 25MB 입니다.

**Heap 이 525MB 까지 갔는데 죽지 않았습니다.** 판정식이 `heap >= limit` 이라면
`525 >= 512` 에서 죽어야 합니다. 그런데 안 죽고, 25MB 로 리셋되고 다시 올라갑니다.

`=128` 일 때는 `150 >= 128` 에서 죽었습니다. 같은 식이 적용되지 않습니다.

그래서 `MEMORY_LIMIT` 을 바꿔가며 따로 실험했습니다.
기록은 `evidence/threshold_study/` 에 있습니다.

| `MEMORY_LIMIT` | Resource Check | Heap 최고 | `CRITICAL` | 결과 |
|---|---|---|---|---|
| 128 | `WARNING: Recommend Over 256MB` | 150MB | 2줄 | **죽음** (137) |
| 200 | `WARNING: Recommend Over 256MB` | 200MB | 2줄 | **죽음** (137) |
| 250 | `WARNING: Recommend Over 256MB` | 250MB | 2줄 | **죽음** (137) |
| 256 | `WARNING: Recommend Over 256MB` | 275MB | 2줄 | **죽음** (137) |
| **260** | **`[ OK ]`** | **275MB** | **0줄** | **70초 생존** |
| 300 | `[ OK ]` | 300MB | 0줄 | 90초 생존 |
| 512 | `[ OK ]` | 525MB | 0줄 | 90초/123초 생존 |

**`=260` 이 결정적입니다.** Heap 이 275MB 까지 올라갔습니다. 설정한 260 을 넘었습니다.
그런데 `CRITICAL` 이 **한 줄도 없습니다.**

결론: **MemoryGuard 는 `MEMORY_LIMIT` 이 256 이하일 때만 종료를 실행합니다.**
Resource Check 가 `WARNING: Recommend Over 256MB` 를 찍는 구간과 정확히 일치합니다.
257 이상이면 Heap 이 임계치를 넘어도 종료하지 않습니다.

경계가 Resource Check 의 권장값(256)과 같다는 것은, 이 정책이
"권장값 미달 설정으로 운영하는 것 자체를 막으려는 장치" 라는 뜻으로 읽힙니다.
"메모리를 너무 적게 할당했으니 그렇게는 못 돌린다" 는 거부입니다.

### 3-4. Heap 은 무한히 늘지 않는다 — 주기적으로 해제된다

3-3 의 실험에서 하나 더 나왔습니다. `=260` 의 Heap 수열입니다.

```
25 50 75 100 125 150 175 200 225 250 275   25 50 75 100 125 150 175 200 225 250 275
```

**275MB 까지 올라간 뒤 25MB 로 리셋되고 다시 같은 길을 갑니다.**
한 주기가 끝나면 전부 해제합니다.

관제가 측정한 `PROC_RSS` 도 같이 리셋됩니다. `evidence/oom_after/monitor.log` 에서
시각을 맞춰 보면 이렇습니다.

| 시각 | `PROC_RSS` | 앱 보고 Heap |
|---|---|---|
| 04:18:28 | 491.6MB | 475MB |
| **04:18:36** | **16.5MB** | **25MB** |
| 04:18:45 | 91.6MB | 75MB |

**실제 물리 메모리도 16.5MB(기본값)로 돌아갑니다.** 앱의 내부 카운터만 리셋되는 것이
아니라 메모리를 진짜로 OS 에 반납합니다.

그래서 엄밀히 말하면 이것은 **영구적인 누수가 아닙니다.** 주기적으로 해제되는
"톱니파(sawtooth) 패턴" 입니다. `MEMORY_LIMIT` 이 257 이상이면 메모리가 무한히
늘어나지는 않습니다.

리셋이 일어나는 지점은 `limit` 에 따라 달랐습니다 (260 → 275, 512 → 525).
**정확한 계산식은 확인하지 못했습니다.** 바이너리 내부를 보지 않았습니다.

### 3-5. 그래도 왜 애플리케이션이 스스로 죽는 쪽이 나은가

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
`Self-terminating process 24 to prevent system instability.` 라는 문구가 그 뜻입니다.
덕분에 (a) 시스템 전체는 살아 있고 (b) 누가 왜 죽었는지 기록이 남습니다.
이 리포트를 쓸 수 있는 것도 그 로그가 남았기 때문입니다.

## 4. Workaround & Verification (조치 및 검증)

### 4-1. 조치 내용

환경변수 `MEMORY_LIMIT` 을 **128MB → 512MB** 로 올렸습니다.

```bash
MEMORY_LIMIT=512 CPU_MAX_OCCUPY=10 MULTI_THREAD_ENABLE=false bash bin/scenario.sh oom_after
```

Resource Check 가 "256MB 를 넘기길 권장" 했으니 그것을 따른 조치입니다.
동시에 **그 권장값이 MemoryGuard 발동 경계와 같다는 것**을 3-3 에서 확인했으므로,
이 조치는 임계치를 올리는 것 이상의 효과가 있습니다 — 정책 자체가 꺼집니다.

### 4-2. Before & After 비교

| 항목 | Before (`MEMORY_LIMIT=128`) | After (`MEMORY_LIMIT=512`) |
|---|---|---|
| Resource Check | **`WARNING: Recommend Over 256MB`** | **`[ OK ]`** |
| 결과 | **21초에 강제 종료** | **123초 생존 (제한 시간 도달)** |
| 종료 코드 | **137 (SIGKILL)** | 종료 안 됨 |
| `CRITICAL` 로그 | 2줄 | **0줄** |
| 관제 샘플 | 4개 | 15개 |
| Heap 최고 | 150MB | **525MB** (임계치 512 초과했으나 종료 안 됨) |
| `PROC_RSS` 최고 | 141.3MB | **416.6MB** |
| Heap 리셋 | 없음 (도달 전에 죽음) | **있음** (525 → 25, 주기 반복) |
| `PROC_CPU` | 0.2 ~ 2.0% | 0.5 ~ 0.7% |

After 의 관제 로그 일부입니다.

```
[2026-11-29 04:19:09] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:0.6% PROC_MEM:7.4% PROC_RSS:291.6MB SYS_CPU:1.0% SYS_MEM:14.9% DISK_USED:8% FIREWALL:unknown
[2026-11-29 04:19:18] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:0.6% PROC_MEM:9.3% PROC_RSS:366.6MB SYS_CPU:1.0% SYS_MEM:16.7% DISK_USED:8% FIREWALL:unknown
[2026-11-29 04:19:26] PROCESS:agent-leak-app-arm64 PID:24 PROC_CPU:0.6% PROC_MEM:10.6% PROC_RSS:416.6MB SYS_CPU:0.5% SYS_MEM:18.1% DISK_USED:8% FIREWALL:unknown
```

읽을 점:

- **누수 속도는 그대로입니다.** 8~9초 간격에 약 75MB — Before 와 같은 8.3MB/초입니다.
  **임계치를 올려도 누수는 멈추지 않습니다.** 설정은 증상이 나타날 시점만 바꿉니다.
- `PROC_CPU` 는 0.7% 아래입니다. 123초 내내 CPU 는 한가했습니다.
- `SYS_MEM` 이 7.8% → 18.1% 로 올랐습니다. 누수가 시스템 전체 메모리를 실제로 먹습니다.
- **원인이 확정됩니다.** `MEMORY_LIMIT` 을 바꿨을 때 결과가 바뀌었으므로,
  종료 원인이 이 설정이라는 것이 증명됩니다. 다른 원인(코드 예외, 외부 kill)이었다면
  이 값을 바꿔도 결과가 안 바뀝니다.

### 4-3. 이 조치의 성격 — 경보를 끈 것에 가깝다

3-3 에서 확인한 것 때문에, 이 조치는 보기보다 위험합니다.

`MEMORY_LIMIT` 을 257 이상으로 올리면 **MemoryGuard 가 아예 작동하지 않습니다.**
Heap 이 임계치를 넘어도 종료하지 않습니다 (`=260` 에서 275MB 까지 가고도 멀쩡했습니다).

즉 이 조치는

- "메모리를 더 쓸 수 있게 여유를 줬다" 가 아니고
- **"메모리를 감시하던 장치를 껐다"** 에 가깝습니다

다행히 3-4 에서 Heap 이 주기적으로 리셋되는 것을 확인했으므로, 이 앱은 그래도
무한히 늘지 않습니다. **하지만 그것은 운이 좋은 것이고, 보호 장치가 꺼진 것은 사실입니다.**
실제 서비스에서 "임계치를 올려서 해결" 한 뒤 보호 로직이 비활성화된 것을 모르고
지내다가 더 큰 장애를 맞는 경우가 있습니다.

### 4-4. 근본 해결 제안

우선순위 순입니다.

**1. 보호 정책이 조건부로 꺼지는 설계를 고친다.**
가장 먼저 고칠 것은 누수가 아니라 **정책의 조건**입니다.
`MEMORY_LIMIT` 이 257 이상이면 MemoryGuard 가 꺼지는 것은 위험합니다.
운영자는 "임계치를 설정했다" 고 생각하는데 실제로는 아무 감시도 없습니다.

- 정책은 항상 켜고, 임계치만 설정값을 따르게 해야 합니다
- 끌 수 있게 하려면 `MEMORY_GUARD_ENABLE` 처럼 **별도 변수로 명시적으로** 끄게 해야 합니다
- 지금처럼 "임계치를 올리면 조용히 꺼진다" 는 가장 나쁜 조합입니다

CPU 쪽도 비슷한 문제가 있습니다 (`reports/02_CPU.md` §4-4 참고).
`CPU_MAX_OCCUPY` 의 허용 범위가 10~100 인데 50 이상은 사실상 쓸 수 없습니다.
**두 설정 모두 "넣을 수 있는 값" 과 "실제로 안전한 값" 이 어긋나 있습니다.**

**2. 메모리를 해제한다.**
다 쓴 데이터를 실제로 버립니다. 작업 단위가 끝나면 그 버퍼를 놓아야 합니다.
3-4 에서 본 주기적 리셋이 그 역할을 하지만, 주기가 너무 길어서
한 주기 안에 500MB 를 쌓습니다.

**3. 캐시에 상한을 둔다.**
`collections.deque(maxlen=N)` 처럼 상한이 있는 자료구조를 쓰면 N 개를 넘을 때
가장 오래된 것이 자동으로 빠집니다. 메모리 사용량이 **고정**됩니다.
2번이 "필요 없어지면 버린다" 라면 이것은 "넘치면 버린다" 입니다.
2번이 설계상 옳지만, 빼먹는 경로가 하나라도 있으면 다시 누수가 되므로
3번이 안전망으로 같이 있어야 합니다.

**4. 누수 자체를 감시 대상에 넣는다.**
`monitor.sh` 가 기록하는 `PROC_RSS` 추이에 "N분 연속 증가" 경보를 걸면 죽기 전에 압니다.
지금은 임계치에 닿는 순간 죽어서 운영자가 사후에만 압니다.

다만 3-4 의 톱니파 패턴 때문에 **단순히 "증가하면 경보" 로는 오경보가 납니다.**
정상 동작에서도 RSS 가 16MB → 500MB 로 오릅니다. 그래서

- 주기의 **최고점이 올라가는지** 를 보거나
- 주기 사이에 **리셋이 일어나는지** 를 보는 쪽이 맞습니다
- "RSS 가 N분 동안 리셋 없이 계속 증가" 가 진짜 누수 신호입니다

**5. OS 레벨로 가둔다.**
애플리케이션을 못 고치면 울타리를 칩니다.
`cgroup` 의 `memory.max` 나 `systemd` 의 `MemoryMax=` 로 하드 상한을 걸면,
앱의 정책과 무관하게 그 선을 넘지 못합니다.
이번 관측도 컨테이너에 `--memory 1g` 를 걸고 했습니다.
MemoryGuard 가 꺼져 있어도(3-3) 호스트까지 번지지 않게 하는 장치입니다.

**6. 운영 임시 방편: 주기적 재시작.**
근본 해결까지 시간이 걸린다면, 측정된 누수 속도(8.3MB/초)와 할당 가능한 메모리로
재시작 주기를 계산해 걸어 둡니다. 근본 해결이 아니라는 것을 티켓에 명시해야 합니다.
