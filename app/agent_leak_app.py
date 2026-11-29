#!/usr/bin/env python3
"""agent_leak_app.py — 대체 구현

[중요] 이 파일은 과정에서 제공하는 agent-app-leak 바이너리가 아니다.

과제 PDF 는 agent-app-leak.zip (x86 / arm64 바이너리) 를 받아서 실행하라고 한다.
그 파일을 받지 못해서, PDF 가 적어 놓은 조건들을 그대로 맞춰 직접 만든 대체품이다.
    - 4-1. 사전 준비 사항 표의 환경변수 / 키파일 / 포트 조건
    - 3. 케이스별 필수 증거 최소 요건에 나오는 로그 문구
      ("Memory limit exceeded...", "SELF-TERMINATED...", "WATCHDOG... SIGTERM", "WAITING... BLOCKED")
    - 8. 결과 예시의 MemoryGuard / Watchdog 로그 모양

제공 바이너리를 받으면 이 파일을 지우고 그것으로 바꾸면 된다.
monitor.sh 는 AGENT_APP_NAME 환경변수로 감시 대상 이름을 바꿀 수 있다.

제공 바이너리와 다를 수 있는 점 (일부러 적어 둔다)
    1. 장애 종류를 AGENT_FAULT_MODE 로 고른다. (leak / cpu / deadlock / normal)
       제공 바이너리는 아마 세 장애가 같은 실행 안에서 조건에 따라 터질 것이다.
       여기서는 케이스를 하나씩 떼어 관측해야 해서 모드를 명시적으로 나눴다.
    2. 누수 속도, CPU 점유 강도, 로그 주기는 AGENT_* 환경변수로 조절한다.
       10분을 기다리지 않고 수십 초 안에 재현하려고 넣었다.
    3. 메모리/CPU 수치는 /proc/self 에서 직접 읽는다. 리눅스 전용이다.

실행
    AGENT_FAULT_MODE=leak     python3 agent_leak_app.py
    AGENT_FAULT_MODE=cpu      python3 agent_leak_app.py
    AGENT_FAULT_MODE=deadlock python3 agent_leak_app.py   (MULTI_THREAD_ENABLE=true 필요)
"""

import os
import pwd
import signal
import socket
import sys
import threading
import time

# ----------------------------------------------------------------------
# Boot Sequence (과제 4-1 사전 준비 사항)
# ----------------------------------------------------------------------
REQUIRED_ENVS = (
    "AGENT_HOME",
    "AGENT_PORT",
    "AGENT_UPLOAD_DIR",
    "AGENT_KEY_PATH",
    "AGENT_LOG_DIR",
)
EXPECTED_KEY = "agent_api_key_test"
FIXED_PORT = 15034
TOTAL_STEPS = 8

TRUE_WORDS = ("true", "1", "yes")
FALSE_WORDS = ("false", "0", "no")

# 프로그램이 시작한 시점의 단조 시계. 로그의 경과 시간 기준점이다.
_START_MONOTONIC = time.monotonic()


def log(message: str) -> None:
    """한 줄 찍는다. flush=True 가 중요하다.

    파이썬은 출력이 터미널이 아니면(파일이나 파이프) 글자를 버퍼에 모아 둔다.
    nohup ... > app.log 로 돌리면 파일이 한참 0바이트로 남는다.
    장애가 터진 순간의 로그를 증거로 써야 하므로 한 줄씩 바로 내보낸다.
    (B4-1 에서 Boot Sequence 출력 파일이 0바이트로 남던 버그가 이것이었다)
    """
    # 타임스탬프를 두 개 찍는다. 그렇게 된 이유가 둘 있다.
    #
    # (1) 시간을 '한 번만' 읽는다.
    #     처음에는 이렇게 썼다.
    #         time.strftime("%Y-%m-%d %H:%M:%S") + f".{int(time.time()*1000) % 1000:03d}"
    #     strftime 과 time.time() 이 각각 시계를 읽는다. 두 호출 사이에 초가 넘어가면
    #     '03:26:01' 의 초와 '02' 의 밀리초가 섞여서 최대 1초쯤 틀어진다.
    #     그래서 now 를 한 번 읽어 초와 밀리초를 같은 값에서 만든다.
    #
    # (2) 벽시계는 뒤로 갈 수 있다. 그래서 단조 시계도 같이 찍는다.
    #     (1)을 고쳤는데도 로그 간격에 음수가 남았다. 직접 열어 보니 이런 지점이 3곳 있었다.
    #         [2026-11-29 03:31:41.765] ... (80%)
    #         [2026-11-29 03:31:39.798] ... (90%)   <- 2초 뒤로
    #     time.time() 은 벽시계(CLOCK_REALTIME)다. NTP 가 시각을 맞추면 뒤로 점프한다.
    #     colima VM 에서 실제로 그런 일이 일어났다. 코드 결함이 아니라 벽시계의 성질이다.
    #     time.monotonic() 은 뒤로 가지 않는다.
    #
    #     벽시계  = "언제 일어난 일인가" (다른 로그/관제 기록과 맞춰 보기)
    #     단조시계 = "얼마나 걸렸나"     (간격 계산은 반드시 이쪽으로)
    now = time.time()
    stamp = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(now))
    elapsed = time.monotonic() - _START_MONOTONIC
    print(f"[{stamp}.{int((now % 1) * 1000):03d}] [+{elapsed:8.3f}s] {message}", flush=True)


def step(index: int, title: str, ok: bool, detail: str) -> None:
    mark = "[OK]" if ok else "[FAIL]"
    print(f"[{index}/{TOTAL_STEPS}] {title.ljust(44)} {mark}", flush=True)
    print(f"... {detail}", flush=True)


def fail(message: str) -> None:
    print(f">>> [SYSTEM] BOOT SEQUENCE FAILED: {message} <<<", flush=True)
    sys.exit(1)


def read_int_env(name: str, low: int, high: int) -> int:
    """정수 환경변수를 범위까지 확인해서 읽는다.

    파이썬 문법 메모
        int("abc") 는 ValueError 를 던진다. try/except 로 잡아서 안내 문구로 바꾼다.
    """
    raw = os.environ.get(name)
    if raw is None:
        fail(f"{name} 환경변수가 없습니다.")
    try:
        value = int(raw)
    except ValueError:
        fail(f"{name} 가 정수가 아닙니다: {raw!r}")
    if not (low <= value <= high):
        fail(f"{name} 가 허용 범위({low}~{high})를 벗어났습니다: {value}")
    return value


def read_bool_env(name: str) -> bool:
    raw = (os.environ.get(name) or "").strip().lower()
    if raw in TRUE_WORDS:
        return True
    if raw in FALSE_WORDS:
        return False
    fail(f"{name} 는 true/false (1/0, yes/no) 중 하나여야 합니다: {raw!r}")


def boot_sequence() -> dict:
    print("====== AGENT APP BOOT SEQUENCE ======", flush=True)

    # 1) root 금지
    uid = os.getuid()
    try:
        user = pwd.getpwuid(uid).pw_name
    except KeyError:
        user = f"uid={uid}"
    # $USER 를 안 쓰는 이유: docker exec / su / cron 에서는 비어 있을 수 있다.
    # pwd.getpwuid 는 커널이 아는 uid 를 직접 조회하므로 항상 맞다. (B4-1 에서 겪은 버그)
    ok = uid != 0
    step(1, "Checking execution account (non-root)", ok, f"user={user} uid={uid}")
    if not ok:
        fail("root 로는 실행할 수 없습니다.")

    # 2) 필수 환경변수
    missing = [name for name in REQUIRED_ENVS if not os.environ.get(name)]
    step(2, "Checking required environment variables", not missing,
         "all present" if not missing else f"missing={missing}")
    if missing:
        fail(f"환경변수 누락: {missing}")

    home = os.environ["AGENT_HOME"]

    # 3) 포트 번호 고정값
    port = int(os.environ["AGENT_PORT"]) if os.environ["AGENT_PORT"].isdigit() else -1
    ok = port == FIXED_PORT
    step(3, f"Checking AGENT_PORT == {FIXED_PORT}", ok, f"AGENT_PORT={os.environ['AGENT_PORT']}")
    if not ok:
        fail(f"AGENT_PORT 는 {FIXED_PORT} 고정입니다.")

    # 4) 업로드 디렉터리 / 키 경로 / 로그 디렉터리
    upload = os.environ["AGENT_UPLOAD_DIR"]
    key_path = os.environ["AGENT_KEY_PATH"]
    log_dir = os.environ["AGENT_LOG_DIR"]
    problems = []
    if not os.path.isdir(upload):
        problems.append(f"AGENT_UPLOAD_DIR 없음: {upload}")
    if not os.path.isdir(key_path):
        problems.append(f"AGENT_KEY_PATH 없음: {key_path}")
    if not os.path.isdir(log_dir):
        problems.append(f"AGENT_LOG_DIR 없음: {log_dir}")
    elif not os.access(log_dir, os.W_OK):
        problems.append(f"AGENT_LOG_DIR 쓰기 권한 없음: {log_dir}")
    step(4, "Checking directories (upload/key/log)", not problems,
         "ok" if not problems else "; ".join(problems))
    if problems:
        fail("; ".join(problems))

    # 5) secret.key
    secret = os.path.join(key_path, "secret.key")
    content = None
    if os.path.isfile(secret):
        with open(secret, encoding="utf-8") as handle:
            content = handle.read().strip()
    ok = content == EXPECTED_KEY
    step(5, "Checking secret.key content", ok,
         f"{secret} -> {'match' if ok else repr(content)}")
    if not ok:
        fail(f"{secret} 의 내용이 '{EXPECTED_KEY}' 가 아닙니다.")

    # 6) MEMORY_LIMIT / CPU_MAX_OCCUPY
    memory_limit = read_int_env("MEMORY_LIMIT", 50, 512)
    cpu_max = read_int_env("CPU_MAX_OCCUPY", 10, 100)
    step(6, "Checking MEMORY_LIMIT / CPU_MAX_OCCUPY", True,
         f"MEMORY_LIMIT={memory_limit}MB CPU_MAX_OCCUPY={cpu_max}%")

    # 7) MULTI_THREAD_ENABLE
    multi = read_bool_env("MULTI_THREAD_ENABLE")
    step(7, "Checking MULTI_THREAD_ENABLE", True, f"MULTI_THREAD_ENABLE={multi}")

    # 8) 포트 바인딩
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        sock.bind(("0.0.0.0", FIXED_PORT))
        sock.listen(16)
    except OSError as exc:
        step(8, f"Binding 0.0.0.0:{FIXED_PORT}", False, str(exc))
        fail(f"포트 {FIXED_PORT} 를 열 수 없습니다: {exc}")
    step(8, f"Binding 0.0.0.0:{FIXED_PORT}", True, "listening")

    print(">>> [SYSTEM] BOOT SEQUENCE COMPLETE <<<", flush=True)
    print(f">>> [SYSTEM] PID {os.getpid()} <<<", flush=True)
    return {
        "home": home,
        "log_dir": log_dir,
        "memory_limit": memory_limit,
        "cpu_max": cpu_max,
        "multi_thread": multi,
        "socket": sock,
        "user": user,
    }


# ----------------------------------------------------------------------
# /proc 에서 자기 자원 사용량 읽기
# ----------------------------------------------------------------------
def rss_mb() -> float:
    """/proc/self/status 의 VmRSS 를 MB 로.

    VmRSS 는 실제로 물리 메모리에 올라가 있는 양이다. (가상 메모리 VmSize 가 아니다)
    MemoryGuard 는 물리 메모리를 기준으로 판단해야 한다.
    """
    with open("/proc/self/status", encoding="utf-8") as handle:
        for line in handle:
            if line.startswith("VmRSS:"):
                kb = int(line.split()[1])
                return kb / 1024.0
    return 0.0


_CLK_TCK = os.sysconf("SC_CLK_TCK")


def cpu_ticks() -> int:
    """/proc/self/stat 에서 utime + stime (단위: 클럭 틱)."""
    with open("/proc/self/stat", encoding="utf-8") as handle:
        fields = handle.read().split()
    # 프로세스 이름에 공백이 있을 수 있어서 ')' 뒤부터 센다.
    # 표준 순서에서 utime 은 14번째, stime 은 15번째 필드다 (1부터 셀 때).
    return int(fields[13]) + int(fields[14])


class CpuMeter:
    """두 시점의 틱 차이를 경과 시간으로 나눠 CPU 점유율을 낸다.

    한 시점의 값만으로는 '지금 몇 %' 를 알 수 없다. 누적값이기 때문이다.
    B4-1 의 monitor.sh 가 /proc/stat 을 두 번 읽는 것과 같은 이유다.
    """

    def __init__(self) -> None:
        self.prev_ticks = cpu_ticks()
        self.prev_time = time.time()

    def percent(self) -> float:
        now_ticks = cpu_ticks()
        now_time = time.time()
        elapsed = now_time - self.prev_time
        if elapsed <= 0:
            return 0.0
        used = (now_ticks - self.prev_ticks) / _CLK_TCK
        self.prev_ticks = now_ticks
        self.prev_time = now_time
        return used / elapsed * 100.0


# ----------------------------------------------------------------------
# 장애 1. Memory Leak -> MemoryGuard
# ----------------------------------------------------------------------
def run_memory_leak(config: dict) -> None:
    """일부러 메모리를 해제하지 않고 쌓는다. 임계치에 닿으면 스스로 종료한다.

    왜 '누수' 인가
        worker 가 작업 결과를 _cache 라는 리스트에 계속 append 하고 비우지 않는다.
        파이썬은 참조가 남아 있는 객체를 회수하지 않는다. 그래서 가비지 컬렉터가
        있어도 메모리가 줄지 않는다. 실무에서 가장 흔한 누수 모양이다.
    """
    limit = config["memory_limit"]
    chunk_mb = int(os.environ.get("AGENT_LEAK_CHUNK_MB", "8"))
    interval = float(os.environ.get("AGENT_LEAK_INTERVAL", "1.0"))

    _cache: list[bytearray] = []  # <- 여기가 누수 지점. 비우지 않는다.
    log(f"[MemoryGuard] policy active. MEMORY_LIMIT={limit}MB")
    log(f"[Worker] cache task started. chunk={chunk_mb}MB interval={interval}s")

    cycle = 0
    while True:
        cycle += 1
        # bytearray(n) 은 n 바이트를 0으로 채워 실제로 물리 메모리를 차지한다.
        # 빈 리스트에 append 만 하면 가상 메모리만 늘고 RSS 는 안 오를 수 있다.
        _cache.append(bytearray(chunk_mb * 1024 * 1024))
        rss = rss_mb()
        log(
            f"[Worker] cycle={cycle} cached_chunks={len(_cache)} "
            f"RSS={rss:.1f}MB / limit={limit}MB"
        )

        if rss >= limit:
            log(
                f"[CRITICAL] [MemoryGuard] Memory limit exceeded "
                f"({rss:.0f}MB >= {limit}MB) / (Recommend Over {limit * 2}MB)"
            )
            log(
                f"[CRITICAL] [MemoryGuard] Self-terminating process {os.getpid()} "
                "to prevent system instability."
            )
            print(">>> [SYSTEM] SELF-TERMINATED (Memory Limit Exceeded) <<<", flush=True)
            # SIGKILL 로 자기를 죽인다. PDF 결과 예시가 SIGKILL 이라고 적고 있다.
            os.kill(os.getpid(), signal.SIGKILL)

        time.sleep(interval)


# ----------------------------------------------------------------------
# 장애 2. CPU Spike -> Watchdog
# ----------------------------------------------------------------------
def run_cpu_spike(config: dict) -> None:
    """CPU 를 계속 돌린다. 점유율이 CPU_MAX_OCCUPY 를 넘으면 SIGTERM 으로 종료한다.

    SIGKILL(메모리) 과 SIGTERM(CPU) 을 다르게 쓴 이유
        PDF 결과 예시가 그렇게 적고 있다.
        메모리는 '시스템 전체 불안정' 이라 즉시 끊고(SIGKILL),
        CPU 는 '보호 조치' 라 정리할 기회를 주고 끊는다(SIGTERM).
    """
    cpu_max = config["cpu_max"]
    grace = int(os.environ.get("AGENT_CPU_GRACE_SAMPLES", "3"))
    interval = float(os.environ.get("AGENT_CPU_INTERVAL", "1.0"))

    log(f"[Watchdog] policy active. CPU_MAX_OCCUPY={cpu_max}%")
    log("[Worker] compute task started (busy loop)")

    meter = CpuMeter()
    over_count = 0
    deadline = time.time() + interval
    cycle = 0
    spin = 0

    while True:
        # 바쁜 루프. interval 이 지날 때까지 계산만 한다.
        while time.time() < deadline:
            spin = (spin * 31 + 7) % 1000003
        deadline = time.time() + interval
        cycle += 1

        usage = meter.percent()
        log(f"[Worker] cycle={cycle} CPU={usage:.1f}% / max={cpu_max}% spin={spin}")

        if usage > cpu_max:
            over_count += 1
            log(
                f"[WARNING] [Watchdog] CPU occupancy over threshold "
                f"({usage:.1f}% > {cpu_max}%) {over_count}/{grace}"
            )
        else:
            over_count = 0

        if over_count >= grace:
            log(
                f"[CRITICAL] [Watchdog] CPU occupancy exceeded {cpu_max}% "
                f"for {grace} consecutive samples."
            )
            print(
                "[SYSTEM] WATCHDOG: INITIATING EMERGENCY ABORT (SIGTERM)",
                flush=True,
            )
            print(">>> [SYSTEM] SELF-TERMINATED (CPU Occupancy Exceeded) <<<", flush=True)
            os.kill(os.getpid(), signal.SIGTERM)
            time.sleep(1)  # 신호가 처리될 시간


# ----------------------------------------------------------------------
# 장애 3. Deadlock
# ----------------------------------------------------------------------
LOCK_A = threading.Lock()
LOCK_B = threading.Lock()


def _worker_ab(hold: float) -> None:
    """A 를 잡고 나서 B 를 잡으려 한다."""
    log("[Thread-A] Task Started. acquiring LOCK_A...")
    LOCK_A.acquire()
    log("[Thread-A] LOCK_A acquired. Calculating... (50%)")
    time.sleep(hold)  # 이 틈에 Thread-B 가 LOCK_B 를 잡는다
    log("[Thread-A] WAITING for LOCK_B... BLOCKED")
    LOCK_B.acquire()  # 영원히 돌아오지 않는다
    log("[Thread-A] LOCK_B acquired. (여기는 찍히지 않는다)")


def _worker_ba(hold: float) -> None:
    """B 를 잡고 나서 A 를 잡으려 한다. 순서가 반대다."""
    log("[Thread-B] Task Started. acquiring LOCK_B...")
    LOCK_B.acquire()
    log("[Thread-B] LOCK_B acquired. Calculating... (50%)")
    time.sleep(hold)
    log("[Thread-B] WAITING for LOCK_A... BLOCKED")
    LOCK_A.acquire()  # 영원히 돌아오지 않는다
    log("[Thread-B] LOCK_A acquired. (여기는 찍히지 않는다)")


def run_deadlock(config: dict) -> None:
    """교착상태를 일부러 만든다.

    교착상태 4대 조건이 모두 성립하는 모양이다.
        상호 배제  threading.Lock 은 한 번에 한 스레드만 잡는다
        점유 대기  A 를 잡은 채로 B 를 기다린다 (잡은 걸 놓지 않는다)
        비선점     남이 잡은 락을 강제로 빼앗을 수 없다
        순환 대기  A->B 를 기다리는 스레드와 B->A 를 기다리는 스레드가 원을 이룬다

    MULTI_THREAD_ENABLE=false 면 두 작업을 한 스레드에서 순서대로 돌린다.
    그러면 순환 대기가 생기지 않아서 정상 종료한다. 이것이 Before/After 비교의 After 다.
    """
    hold = float(os.environ.get("AGENT_DEADLOCK_HOLD", "2.0"))

    if not config["multi_thread"]:
        log("[Scheduler] MULTI_THREAD_ENABLE=false — 단일 스레드로 순차 실행합니다.")
        log("[Main] task 1: LOCK_A -> LOCK_B")
        with LOCK_A:
            with LOCK_B:
                log("[Main] task 1 done. (100%)")
        log("[Main] task 2: LOCK_B -> LOCK_A")
        with LOCK_B:
            with LOCK_A:
                log("[Main] task 2 done. (100%)")
        log("[Main] 모든 작업 완료. 교착상태 없음.")
        print(">>> [SYSTEM] COMPLETED NORMALLY (single-thread mode) <<<", flush=True)
        return

    log("[Scheduler] MULTI_THREAD_ENABLE=true — 워커 2개를 동시에 돌립니다.")
    log("[Scheduler] lock acquisition order: Thread-A = A->B / Thread-B = B->A")

    t1 = threading.Thread(target=_worker_ab, args=(hold,), name="Thread-A")
    t2 = threading.Thread(target=_worker_ba, args=(hold,), name="Thread-B")
    t1.start()
    t2.start()

    t1.join(timeout=hold * 2 + 2)
    t2.join(timeout=1)
    log("[Main] 두 워커가 끝나지 않았습니다. 이후 로그가 멈춥니다.")
    log("[Main] 프로세스는 살아 있습니다 (PID 유지). ps / top -H 로 확인하세요.")

    # 여기서 영원히 멈춘다. 프로세스는 죽지 않는다. 그게 데드락의 증상이다.
    while True:
        time.sleep(3600)


# ----------------------------------------------------------------------
# 정상 모드 — 보너스(스케줄링 추론)용 워커 로그
# ----------------------------------------------------------------------
def run_normal(config: dict) -> None:
    """세 워커가 번갈아 진행률을 찍는다. 보너스 과제의 로그 재료.

    GIL 때문에 파이썬 스레드는 한 번에 하나만 바이트코드를 돌린다.
    인터프리터가 일정 시간마다 스레드를 갈아 끼우므로(sys.setswitchinterval)
    로그에는 A, B, C 가 번갈아 끼어드는 모양이 남는다.
    """
    duration = float(os.environ.get("AGENT_NORMAL_SECONDS", "20"))
    stop_at = time.time() + duration

    def worker(name: str) -> None:
        progress = 0
        while time.time() < stop_at:
            progress = (progress + 10) % 110
            log(f"[Thread-{name}] Calculating... ({progress}%)")
            # 짧은 계산 후 양보. 실제 스레드 교체 지점을 만든다.
            x = 0
            for i in range(20000):
                x += i * i
            time.sleep(0.05)

    threads = [
        threading.Thread(target=worker, args=(name,), name=f"Thread-{name}")
        for name in ("A", "B", "C")
    ]
    log(f"[Scheduler] starting 3 workers for {duration}s")
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    log("[Scheduler] all workers finished")
    print(">>> [SYSTEM] COMPLETED NORMALLY <<<", flush=True)


# ----------------------------------------------------------------------
MODES = {
    "leak": run_memory_leak,
    "cpu": run_cpu_spike,
    "deadlock": run_deadlock,
    "normal": run_normal,
}


def main() -> None:
    mode = (os.environ.get("AGENT_FAULT_MODE") or "leak").strip().lower()
    if mode not in MODES:
        print(
            f">>> [SYSTEM] unknown AGENT_FAULT_MODE={mode!r}. "
            f"choose from {sorted(MODES)} <<<",
            flush=True,
        )
        sys.exit(1)

    config = boot_sequence()
    print(f">>> [SYSTEM] FAULT MODE: {mode} <<<", flush=True)
    MODES[mode](config)


if __name__ == "__main__":
    main()
