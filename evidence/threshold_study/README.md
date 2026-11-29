# MemoryGuard 발동 조건 실험

`MEMORY_LIMIT` 을 바꿔가며 MemoryGuard 가 실제로 발동하는지 관측한 기록이다.
`oom_before` / `oom_after` 두 번만으로는 설명이 안 되는 점이 있어서 따로 돌렸다.

설명이 안 됐던 점
    `MEMORY_LIMIT=512` 로 돌렸더니 Heap 이 525MB 까지 올라갔다. 512 를 넘었는데 죽지 않았다.
    그런데 `=128` 일 때는 150MB 에서 죽었다. 판정식이 `heap >= limit` 이라면
    525 >= 512 에서도 죽어야 한다.

돌린 명령은 `probe_script.sh` 에 있다. 각 값마다 70~90초 돌리고
Resource Check 줄 / Heap 수열 / CRITICAL 줄을 기록했다.

## 결과

| MEMORY_LIMIT | Resource Check | Heap 최고 | CRITICAL | 결과 |
|---|---|---|---|---|
| 128 | `WARNING: Recommend Over 256MB` | 150MB | 2줄 | 죽음 (137) |
| 200 | `WARNING: Recommend Over 256MB` | 200MB | 2줄 | 죽음 (137) |
| 250 | `WARNING: Recommend Over 256MB` | 250MB | 2줄 | 죽음 (137) |
| 256 | `WARNING: Recommend Over 256MB` | 275MB | 2줄 | 죽음 (137) |
| **260** | **`[ OK ]`** | **275MB** | **0줄** | **70초 생존** |
| 300 | (OK) | 300MB | 0줄 | 90초 생존 |
| 512 | `[ OK ]` | 525MB | 0줄 | 90초 생존 |

## 결론

**MemoryGuard 는 `MEMORY_LIMIT` 이 256 이하일 때만 종료를 실행한다.**
즉 Resource Check 가 `WARNING: Recommend Over 256MB` 를 찍는 구간에서만 작동한다.

257 이상이면 Heap 이 임계치를 넘어도 종료하지 않는다.
`=260` 이 결정적이다. Heap 이 275MB 까지 갔는데(260 초과) CRITICAL 이 한 줄도 없다.

## 덧붙여 관측된 것

Heap 은 끝없이 늘지 않고 **일정 지점에서 25MB 로 리셋되고 다시 올라간다.**
`=260` 의 Heap 수열이 그것을 보여준다.

    25 50 75 100 125 150 175 200 225 250 275 25 50 75 100 125 150 175 200 225 250 275

즉 워커가 메모리를 쌓다가 한 주기가 끝나면 전부 해제한다.
`monitor.sh` 가 측정한 `PROC_RSS` 도 같이 리셋된다 (`evidence/oom_after/monitor.log` 참고).
그래서 `MEMORY_LIMIT` 이 257 이상이면 메모리가 무한히 늘어나지는 않는다.

리셋이 일어나는 지점은 `limit` 에 따라 달랐다 (260 → 275, 512 → 525).
정확한 계산식은 확인하지 못했다. 바이너리 내부는 보지 않았다 (과제 제약).
