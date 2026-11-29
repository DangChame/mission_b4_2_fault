#!/bin/bash
#
# scenario.sh — 장애 하나를 재현하고 증거를 모은다.
#
#   사용법:  scenario.sh <leak|cpu|deadlock|normal> <라벨>
#   예:      scenario.sh leak before
#            MEMORY_LIMIT=512 scenario.sh leak after
#
# 하는 일
#   1) 환경을 갖춘다 (디렉터리, secret.key, 환경변수)
#   2) 앱을 백그라운드로 띄우고 실행 로그를 파일에 남긴다
#   3) monitor.sh 를 2초마다 돌려 관제 로그를 쌓는다
#   4) 프로세스가 죽거나 제한 시간이 되면 멈추고, ps / top 출력을 같이 저장한다
#
# 증거 파일은 모두 evidence/<모드>_<라벨>/ 아래 들어간다.
#
# set -e 를 쓰지 않는 이유
#   앱이 죽는 것 자체가 관측 대상이다. 명령 하나 실패에 스크립트가 같이 죽으면
#   그 뒤의 증거 수집이 안 된다.

set -o pipefail

MODE="${1:-}"
LABEL="${2:-run}"
if [ -z "$MODE" ]; then
    echo "사용법: $0 <leak|cpu|deadlock|normal> [라벨]" >&2
    exit 2
fi

REPO="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$REPO/evidence/${MODE}_${LABEL}"
APP="$REPO/app/agent_leak_app.py"
MONITOR="$REPO/bin/monitor.sh"

MAX_SECONDS="${SCENARIO_MAX_SECONDS:-90}"
SAMPLE_INTERVAL="${SCENARIO_SAMPLE_INTERVAL:-2}"

# ======================================================================
# 1) 앱이 요구하는 환경
# ======================================================================
export AGENT_HOME="${AGENT_HOME:-$HOME/agent}"
export AGENT_PORT=15034
export AGENT_UPLOAD_DIR="$AGENT_HOME/upload_files"
export AGENT_KEY_PATH="$AGENT_HOME/api_keys"
export AGENT_LOG_DIR="${AGENT_LOG_DIR:-$AGENT_HOME/logs}"
export MEMORY_LIMIT="${MEMORY_LIMIT:-128}"
export CPU_MAX_OCCUPY="${CPU_MAX_OCCUPY:-20}"
export MULTI_THREAD_ENABLE="${MULTI_THREAD_ENABLE:-true}"
export AGENT_FAULT_MODE="$MODE"
export AGENT_APP_NAME="agent_leak_app.py"

mkdir -p "$AGENT_UPLOAD_DIR" "$AGENT_KEY_PATH" "$AGENT_LOG_DIR" "$OUT"
echo -n "agent_api_key_test" > "$AGENT_KEY_PATH/secret.key"

APP_LOG="$OUT/app.log"
MON_LOG="$AGENT_LOG_DIR/monitor.log"

# 지난 실행의 증거를 먼저 치운다.
#
# cpu_top.txt 와 threads.txt 는 샘플마다 >> 로 덧붙이는 파일이다.
# 비우지 않고 다시 돌리면 두 실행의 로그가 한 파일에 섞인다.
# 실제로 그렇게 섞인 적이 있어서(03:30 실행과 03:38 실행이 같은 파일에) 여기를 넣었다.
# 리포트가 인용하는 증거는 반드시 한 실행에서 나온 것이어야 한다.
rm -f "$OUT"/monitor_sample_*.txt "$OUT/cpu_top.txt" "$OUT/threads.txt"
: > "$APP_LOG"
: > "$MON_LOG"

{
    echo "scenario   : $MODE / $LABEL"
    echo "started at : $(date '+%Y-%m-%d %H:%M:%S')"
    echo "user       : $(id -un) (uid $(id -u))"
    echo
    echo "MEMORY_LIMIT        = $MEMORY_LIMIT"
    echo "CPU_MAX_OCCUPY      = $CPU_MAX_OCCUPY"
    echo "MULTI_THREAD_ENABLE = $MULTI_THREAD_ENABLE"
    echo "AGENT_FAULT_MODE    = $AGENT_FAULT_MODE"
    echo "AGENT_HOME          = $AGENT_HOME"
    echo
    echo "extra tuning (대체 앱 전용, 재현 시간 단축용)"
    echo "AGENT_LEAK_CHUNK_MB      = ${AGENT_LEAK_CHUNK_MB:-8 (기본)}"
    echo "AGENT_LEAK_INTERVAL      = ${AGENT_LEAK_INTERVAL:-1.0 (기본)}"
    echo "AGENT_CPU_GRACE_SAMPLES  = ${AGENT_CPU_GRACE_SAMPLES:-3 (기본)}"
    echo "AGENT_DEADLOCK_HOLD      = ${AGENT_DEADLOCK_HOLD:-2.0 (기본)}"
} > "$OUT/env.txt"

echo "=== [$MODE / $LABEL] 시작 ==="
cat "$OUT/env.txt"
echo

# ======================================================================
# 2) 앱 실행
# ======================================================================
cd "$REPO/app" || exit 1
python3 "$APP" >> "$APP_LOG" 2>&1 &
APP_PID=$!
echo "app pid (셸이 본 값): $APP_PID"

# Boot Sequence 가 끝날 때까지 잠깐 기다린다
for _ in 1 2 3 4 5 6 7 8 9 10; do
    grep -q "BOOT SEQUENCE" "$APP_LOG" 2>/dev/null && break
    sleep 0.3
done

if grep -q "BOOT SEQUENCE FAILED" "$APP_LOG"; then
    echo "[ERROR] Boot Sequence 실패. app.log 를 보세요." >&2
    cat "$APP_LOG" >&2
    exit 1
fi

# ======================================================================
# 3) 관제 루프
# ======================================================================
START=$(date +%s)
SAMPLE=0
while :; do
    NOW=$(date +%s)
    ELAPSED=$(( NOW - START ))
    [ "$ELAPSED" -ge "$MAX_SECONDS" ] && { echo "[INFO] 제한 시간 ${MAX_SECONDS}s 도달"; break; }

    if ! kill -0 "$APP_PID" 2>/dev/null; then
        echo "[INFO] ${ELAPSED}s 경과 — 프로세스가 사라졌습니다."
        break
    fi

    SAMPLE=$(( SAMPLE + 1 ))
    bash "$MONITOR" > "$OUT/monitor_sample_$(printf '%02d' "$SAMPLE").txt" 2>&1

    # CPU 증거: top / ps 로 '특정 프로세스' 의 점유율을 남긴다
    # (monitor.sh 의 PROC_CPU 는 ps 의 %cpu = 태어난 뒤 평균이라 순간값이 아니다.
    #  top -b -n2 의 두 번째 묶음이 '직전 구간' 의 순간값이다.)
    if [ "$MODE" = "cpu" ]; then
        {
            echo "--- sample $SAMPLE (t+${ELAPSED}s) ---"
            echo "[top -b -n2 -d 1 -p \$PID  (두 번째 묶음이 순간값)]"
            top -b -n2 -d 1 -p "$APP_PID" 2>/dev/null | tail -12 || echo "(없음)"
            echo
            echo "[ps -p \$PID -o pid,stat,pcpu,pmem,etimes,time,comm]"
            ps -p "$APP_PID" -o pid,stat,pcpu,pmem,etimes,time,comm 2>/dev/null || echo "(없음)"
            echo
        } >> "$OUT/cpu_top.txt"
    fi

    # 데드락 증거: 스레드별 상태를 같이 남긴다
    if [ "$MODE" = "deadlock" ]; then
        {
            echo "--- sample $SAMPLE (t+${ELAPSED}s) ---"
            echo "[ps -ef | grep agent_leak_app]"
            ps -ef | grep "[a]gent_leak_app" || echo "(없음)"
            echo
            echo "[ps -L -p \$PID -o pid,tid,stat,pcpu,pmem,wchan:20,comm]"
            ps -L -p "$APP_PID" -o pid,tid,stat,pcpu,pmem,wchan:20,comm 2>/dev/null || echo "(없음)"
            echo
        } >> "$OUT/threads.txt"
    fi

    sleep "$SAMPLE_INTERVAL"
done

# ======================================================================
# 4) 마무리 증거
# ======================================================================
# 아직 살아 있는지 먼저 본다.
#
# 여기서 그냥 wait 을 부르면 안 된다.
# 살아남는 시나리오(CPU_MAX_OCCUPY=100, 데드락)에서는 프로세스가 끝나지 않으므로
# wait 이 영원히 돌아오지 않는다. 처음에 그렇게 짰다가 스크립트가 멈췄다.
if kill -0 "$APP_PID" 2>/dev/null; then
    STILL_ALIVE="yes"
    EXIT_CODE="-"
else
    STILL_ALIVE="no"
    wait "$APP_PID" 2>/dev/null
    EXIT_CODE=$?
fi

{
    echo "ended at  : $(date '+%Y-%m-%d %H:%M:%S')"
    echo "elapsed   : $(( $(date +%s) - START ))s"
    echo "samples   : $SAMPLE"
    echo "exit code : $EXIT_CODE"
    case "$EXIT_CODE" in
        137) echo "            (128+9 = SIGKILL. MemoryGuard 가 SIGKILL 로 끊었다)" ;;
        143) echo "            (128+15 = SIGTERM. Watchdog 가 SIGTERM 으로 끊었다)" ;;
        0)   echo "            (정상 종료)" ;;
        -)   echo "            (제한 시간까지 종료되지 않았다)" ;;
    esac
    echo
    echo "[제한 시간 도달 시점의 프로세스 생존 여부]"
    if [ "$STILL_ALIVE" = "yes" ]; then
        echo "살아 있음 (PID $APP_PID)"
        echo
        echo "[ps -ef | grep agent_leak_app]"
        ps -ef | grep "[a]gent_leak_app" || echo "(없음)"
        echo
        echo "[ps -L -p $APP_PID -o pid,tid,stat,pcpu,pmem,wchan:22,comm]"
        ps -L -p "$APP_PID" -o pid,tid,stat,pcpu,pmem,wchan:22,comm 2>/dev/null || echo "(없음)"
    else
        echo "죽었음"
    fi
} > "$OUT/result.txt"

cp "$MON_LOG" "$OUT/monitor.log" 2>/dev/null

# 남아 있으면 정리한다. $$ 를 거르는 이유는 자기 셸을 죽이지 않기 위해서다.
# (B4-1 에서 pkill -f 로 자기 셸을 죽여 exit 143 이 났던 적이 있다)
pkill -f "[a]gent_leak_app.py" 2>/dev/null

echo
cat "$OUT/result.txt"
echo "증거: $OUT"
