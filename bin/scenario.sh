#!/bin/bash
#
# scenario.sh — 장애 하나를 재현하고 증거를 모은다.
#
#   사용법:  scenario.sh <라벨>
#   예:      MEMORY_LIMIT=128 CPU_MAX_OCCUPY=10 MULTI_THREAD_ENABLE=false \
#              scenario.sh oom_before
#
# 하는 일
#   1) 제공 바이너리가 요구하는 환경을 갖춘다 (디렉터리, secret.key, 환경변수)
#   2) 바이너리를 백그라운드로 띄우고 실행 로그를 파일에 남긴다
#   3) 실제 워커 PID(자식)를 찾아서, monitor.sh 로 주기적으로 관제한다
#   4) 프로세스가 죽거나 제한 시간이 되면 멈추고 ps / top 출력을 같이 저장한다
#
# 증거 파일은 모두 evidence/<라벨>/ 아래 들어간다.
#
# set -e 를 쓰지 않는 이유
#   앱이 죽는 것 자체가 관측 대상이다. 명령 하나 실패에 스크립트가 같이 죽으면
#   그 뒤의 증거 수집이 안 된다.

set -o pipefail

LABEL="${1:-run}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$REPO/evidence/$LABEL"
MONITOR="$REPO/bin/monitor.sh"

MAX_SECONDS="${SCENARIO_MAX_SECONDS:-90}"
SAMPLE_INTERVAL="${SCENARIO_SAMPLE_INTERVAL:-3}"

# ======================================================================
# 0) 제공 바이너리 고르기
# ======================================================================
# zip 안에 arm64 와 x86 두 개가 들어 있다. 돌고 있는 커널에 맞는 것을 쓴다.
case "$(uname -m)" in
    aarch64|arm64) ARCH_SUFFIX="arm64" ;;
    x86_64|amd64)  ARCH_SUFFIX="x86" ;;
    *) echo "[ERROR] 지원하지 않는 아키텍처: $(uname -m)" >&2; exit 2 ;;
esac
APP="$REPO/vendor/agent-leak-app-$ARCH_SUFFIX"

if [ ! -x "$APP" ]; then
    cat >&2 <<MSG
[ERROR] 제공 바이너리가 없습니다: $APP

과정에서 받은 agent-app-leak.zip 을 풀어서 vendor/ 에 넣으세요.

    unzip agent-app-leak.zip -d /tmp/agentzip
    mkdir -p "$REPO/vendor"
    cp /tmp/agentzip/agent-leak-app-* "$REPO/vendor/"
    chmod +x "$REPO/vendor/"agent-leak-app-*

바이너리는 과정 배포물이라 이 저장소에 올리지 않았습니다 (.gitignore).
MSG
    exit 2
fi

# ======================================================================
# 1) 바이너리가 요구하는 환경 (과제 PDF 4-1 사전 준비 사항 표)
# ======================================================================
export AGENT_HOME="${AGENT_HOME:-$HOME/agent}"
export AGENT_PORT=15034
export AGENT_UPLOAD_DIR="$AGENT_HOME/upload_files"
export AGENT_KEY_PATH="$AGENT_HOME/api_keys"
export AGENT_LOG_DIR="${AGENT_LOG_DIR:-$AGENT_HOME/logs}"
export MEMORY_LIMIT="${MEMORY_LIMIT:-128}"
export CPU_MAX_OCCUPY="${CPU_MAX_OCCUPY:-10}"
export MULTI_THREAD_ENABLE="${MULTI_THREAD_ENABLE:-false}"
export AGENT_APP_NAME="agent-leak-app-$ARCH_SUFFIX"

mkdir -p "$AGENT_UPLOAD_DIR" "$AGENT_KEY_PATH" "$AGENT_LOG_DIR" "$OUT"
printf '%s' "agent_api_key_test" > "$AGENT_KEY_PATH/secret.key"

APP_LOG="$OUT/app.log"
MON_LOG="$AGENT_LOG_DIR/monitor.log"

# 지난 실행의 증거를 먼저 치운다.
# 샘플마다 >> 로 덧붙이는 파일들이라, 비우지 않으면 두 실행의 로그가 한 파일에 섞인다.
# 실제로 그렇게 섞인 적이 있다. 리포트가 인용하는 증거는 한 실행에서 나온 것이어야 한다.
rm -f "$OUT"/monitor_sample_*.txt "$OUT/proc.txt" "$OUT/threads.txt" "$OUT/top.txt"
: > "$APP_LOG"
: > "$MON_LOG"

{
    echo "scenario   : $LABEL"
    echo "started at : $(date '+%Y-%m-%d %H:%M:%S')"
    echo "user       : $(id -un) (uid $(id -u))"
    echo "arch       : $(uname -m) -> $AGENT_APP_NAME"
    echo "binary     : $APP"
    echo "binary sha : $(sha256sum "$APP" 2>/dev/null | cut -c1-64)"
    echo
    echo "MEMORY_LIMIT        = $MEMORY_LIMIT"
    echo "CPU_MAX_OCCUPY      = $CPU_MAX_OCCUPY"
    echo "MULTI_THREAD_ENABLE = $MULTI_THREAD_ENABLE"
    echo "AGENT_HOME          = $AGENT_HOME"
    echo
    echo "SCENARIO_MAX_SECONDS     = $MAX_SECONDS"
    echo "SCENARIO_SAMPLE_INTERVAL = $SAMPLE_INTERVAL"
} > "$OUT/env.txt"

echo "=== [$LABEL] 시작 ==="
cat "$OUT/env.txt"
echo

# ======================================================================
# 2) 바이너리 실행
# ======================================================================
"$APP" >> "$APP_LOG" 2>&1 &
BOOT_PID=$!

# Boot Sequence 가 끝날 때까지 기다린다
for _ in $(seq 1 40); do
    grep -q "All Boot Checks Passed\|Boot Checks Failed\|FAILED" "$APP_LOG" 2>/dev/null && break
    kill -0 "$BOOT_PID" 2>/dev/null || break
    sleep 0.5
done

if ! grep -q "All Boot Checks Passed" "$APP_LOG" 2>/dev/null; then
    echo "[ERROR] Boot Sequence 를 통과하지 못했습니다. app.log 를 보세요." >&2
    cat "$APP_LOG" >&2
    kill -9 "$BOOT_PID" 2>/dev/null
    exit 1
fi

# ----------------------------------------------------------------------
# 실제 워커 PID(자식) 찾기
# ----------------------------------------------------------------------
# PyInstaller 바이너리는 부트로더(부모)가 실제 파이썬 프로세스(자식)를 띄운다.
# 셸이 받은 $! 는 부모다. 부모의 RSS 는 1.5MB 에 고정이고 CPU 도 0% 라서
# 그걸 감시하면 메모리 누수도 CPU 과점유도 안 보인다.
find_worker() {
    local d pid ppid
    for d in /proc/[0-9]*; do
        pid="${d#/proc/}"
        ppid=$(awk '{print $4}' "$d/stat" 2>/dev/null)
        [ "$ppid" = "$BOOT_PID" ] && { echo "$pid"; return 0; }
    done
    return 1
}
WORKER_PID=""
for _ in $(seq 1 20); do
    WORKER_PID=$(find_worker) && [ -n "$WORKER_PID" ] && break
    sleep 0.5
done
if [ -z "$WORKER_PID" ]; then
    echo "[WARNING] 자식 프로세스를 못 찾았습니다. 부모($BOOT_PID)를 감시합니다." >&2
    WORKER_PID="$BOOT_PID"
fi

{
    echo "bootloader PID : $BOOT_PID"
    echo "worker PID     : $WORKER_PID   <- 관제 대상"
    echo
    echo "[ps -ef | grep agent-leak-app]"
    ps -ef | grep "[a]gent-leak-app"
    echo
    echo "[부모/자식 RSS 비교]"
    echo "  bootloader $(grep VmRSS "/proc/$BOOT_PID/status" 2>/dev/null)"
    echo "  worker     $(grep VmRSS "/proc/$WORKER_PID/status" 2>/dev/null)"
} > "$OUT/proc.txt"

echo "bootloader=$BOOT_PID  worker=$WORKER_PID"

# ======================================================================
# 3) 관제 루프
# ======================================================================
START=$(date +%s)
SAMPLE=0
while :; do
    NOW=$(date +%s)
    ELAPSED=$(( NOW - START ))
    [ "$ELAPSED" -ge "$MAX_SECONDS" ] && { echo "[INFO] 제한 시간 ${MAX_SECONDS}s 도달"; break; }

    if ! kill -0 "$WORKER_PID" 2>/dev/null; then
        echo "[INFO] ${ELAPSED}s 경과 — 워커 프로세스가 사라졌습니다."
        break
    fi

    SAMPLE=$(( SAMPLE + 1 ))
    bash "$MONITOR" > "$OUT/monitor_sample_$(printf '%02d' "$SAMPLE").txt" 2>&1

    # 스레드별 상태 — 데드락 진단의 핵심 증거
    {
        echo "--- sample $SAMPLE (t+${ELAPSED}s) ---"
        echo "[ps -L -p $WORKER_PID -o pid,tid,stat,pcpu,pmem,wchan:22,comm]"
        ps -L -p "$WORKER_PID" -o pid,tid,stat,pcpu,pmem,wchan:22,comm 2>/dev/null || echo "(없음)"
        echo "[VmRSS] $(grep VmRSS "/proc/$WORKER_PID/status" 2>/dev/null)"
        echo
    } >> "$OUT/threads.txt"

    # top 순간값 — CPU 과점유 증거
    {
        echo "--- sample $SAMPLE (t+${ELAPSED}s) ---"
        echo "[top -b -n2 -d 1 -p $WORKER_PID  (두 번째 묶음이 순간값)]"
        top -b -n2 -d 1 -p "$WORKER_PID" 2>/dev/null | tail -12 || echo "(없음)"
        echo
    } >> "$OUT/top.txt"

    sleep "$SAMPLE_INTERVAL"
done

# ======================================================================
# 4) 마무리 증거
# ======================================================================
# 여기서 그냥 wait 을 부르면 안 된다.
# 살아남는 시나리오(데드락 등)에서는 프로세스가 끝나지 않아 wait 이 영원히 안 돌아온다.
if kill -0 "$BOOT_PID" 2>/dev/null; then
    STILL_ALIVE="yes"
    EXIT_CODE="-"
else
    STILL_ALIVE="no"
    wait "$BOOT_PID" 2>/dev/null
    EXIT_CODE=$?
fi

{
    echo "ended at  : $(date '+%Y-%m-%d %H:%M:%S')"
    echo "elapsed   : $(( $(date +%s) - START ))s"
    echo "samples   : $SAMPLE"
    echo "exit code : $EXIT_CODE"
    case "$EXIT_CODE" in
        137) echo "            (128+9 = SIGKILL)" ;;
        143) echo "            (128+15 = SIGTERM)" ;;
        0)   echo "            (정상 종료)" ;;
        -)   echo "            (제한 시간까지 종료되지 않았다)" ;;
    esac
    echo
    echo "[제한 시간 도달 시점의 프로세스 생존 여부]"
    if [ "$STILL_ALIVE" = "yes" ]; then
        echo "살아 있음 (bootloader $BOOT_PID / worker $WORKER_PID)"
        echo
        echo "[ps -ef | grep agent-leak-app]"
        ps -ef | grep "[a]gent-leak-app"
        echo
        echo "[ps -L -p $WORKER_PID -o pid,tid,stat,pcpu,pmem,wchan:22,comm]"
        ps -L -p "$WORKER_PID" -o pid,tid,stat,pcpu,pmem,wchan:22,comm 2>/dev/null
        echo
        echo "[VmRSS] $(grep VmRSS "/proc/$WORKER_PID/status" 2>/dev/null)"
    else
        echo "죽었음"
    fi
    echo
    echo "[앱 로그 마지막 5줄]"
    tail -5 "$APP_LOG"
} > "$OUT/result.txt"

cp "$MON_LOG" "$OUT/monitor.log" 2>/dev/null

# 남아 있으면 정리한다.
# pkill -f "agent-leak-app" 이라고 쓰면 이 스크립트 자신의 명령줄에도 그 글자가 있어서
# 자기를 죽인다. 정규식 [a] 는 a 하나와 같지만 pkill 자신의 명령줄과는 안 맞는다.
pkill -f "[a]gent-leak-app" 2>/dev/null

echo
cat "$OUT/result.txt"
echo "증거: $OUT"
