#!/bin/bash
#
# monitor.sh — 시스템 상태 수집 및 로깅
#
# [B4-2] 이 파일은 미션 B4-1 에서 만든 monitor.sh 에 열 세 개를 더한 것이다.
#        PROC_CPU / PROC_MEM / PROC_RSS — 감시 대상 프로세스 하나만의 자원 사용량.
#        B4-1 은 시스템 전체 CPU/MEM 을 기록했는데, B4-2 는
#        "시스템 전체 부하가 아닌 특정 프로세스의 사용률" 을 봐야 해서 열을 늘렸다.
#        원본은 mission_b4_1_linux/bin/monitor.sh 에 그대로 있다.
#
#   경로   : $AGENT_HOME/bin/monitor.sh
#   소유자 : agent-dev
#   그룹   : agent-core
#   권한   : 750 (rwxr-x---)
#   실행자 : agent-admin (cron 매분)
#
# 하는 일
#   1) Health Check  — 앱 프로세스와 포트. 실패하면 exit 1 (복구 대상)
#   2) 상태 점검     — 방화벽. 꺼져 있으면 경고만 하고 계속 (운영 판단 대상)
#   3) 자원 수집     — CPU / MEM / DISK
#   4) 임계값 경고   — CPU>20%, MEM>10%, DISK>80%
#   5) 로그 기록     — /var/log/agent-app/monitor.log 에 한 줄 추가
#   6) 로그 관리     — 10MB 넘으면 돌리고, 10개까지만 보관
#
# Health Check 는 왜 exit 1 이고 방화벽은 왜 경고만인가
#   앱이 죽었거나 포트가 안 열렸으면 서비스가 이미 안 되는 상태다. 더 볼 것이 없다.
#   방화벽이 꺼진 것은 서비스는 되지만 위험한 상태다. 자원 수집은 계속해야 한다.

set -o pipefail
# set -e 는 쓰지 않는다.
# 경고를 모아서 보여줘야 하는데, 명령 하나가 실패할 때마다 스크립트가 죽으면 곤란하다.

# ======================================================================
# 설정
# ======================================================================
APP_NAME="${AGENT_APP_NAME:-agent-leak-app}"
APP_PORT="${AGENT_PORT:-15034}"
LOG_DIR="${AGENT_LOG_DIR:-/var/log/agent-app}"
LOG_FILE="$LOG_DIR/monitor.log"

CPU_THRESHOLD=20
MEM_THRESHOLD=10
DISK_THRESHOLD=80

# 10MB / 10개 — 과제 요구사항.
# 환경변수로 덮어쓸 수 있게 해둔 이유: 회전이 정말 동작하는지 확인하려면
# 10MB 를 채워야 하는데, 작은 값으로 바꿔서 몇 초 안에 검증할 수 있다.
MAX_LOG_SIZE="${AGENT_MAX_LOG_SIZE:-$((10 * 1024 * 1024))}"
MAX_LOG_FILES="${AGENT_MAX_LOG_FILES:-10}"

# ======================================================================
# 1) Health Check — 실패 시 종료
# ======================================================================
echo "====== SYSTEM MONITOR RESULT ======"
echo
echo "[HEALTH CHECK]"

# 앱의 PID 찾기
#
# pgrep -f 로 명령줄 전체를 뒤져야 한다.
# 'python3 agent_app.py' 로 실행되므로 프로세스 이름만 보면 'python3' 이라 못 찾는다.
#
# 그런데 -f 로 찾으면 명령줄에 'agent_app.py' 글자가 들어간 것은 다 걸린다.
#   bash -c "python3 agent_app.py"   <- 래퍼 셸
#   vim agent_app.py                 <- 편집기
# 실제로 돌려보니 파이썬이 아니라 래퍼 셸의 PID 가 잡혔다. 로그에 엉뚱한 PID 가 찍힌다.
#
# 그래서 후보마다 /proc/PID/cmdline 을 열어서, 첫 토큰이 정말 파이썬인지 확인한다.
# /proc/PID/cmdline 은 인자들이 NUL(\0)로 구분되어 있어서 tr 로 줄바꿈으로 바꿔 첫 줄만 본다.
find_app_pid() {
    # 감시할 PID 를 고른다. 그냥 pgrep 결과를 쓰면 안 되는 이유가 두 가지 있다.
    #
    # (1) pgrep -f 는 명령줄에 그 글자가 들어간 것을 다 잡는다.
    #     이 스크립트 자신, 이 스크립트를 띄운 셸, vim 으로 열어 둔 편집기까지 걸린다.
    #     B4-1 에서 실제로 래퍼 셸의 PID 가 잡혀 로그에 엉뚱한 번호가 찍혔다.
    #
    # (2) 제공 바이너리(agent-leak-app)는 PyInstaller 로 묶여 있어서 프로세스가 둘이다.
    #        PID 8  부트로더(부모)  RSS 1.5MB   스레드 1개  WCHAN do_wait
    #        PID 10 실제 워커(자식) RSS 16.8MB  스레드 3개  WCHAN futex_wait_queue
    #     이름이 똑같아서 pgrep 은 둘 다 돌려준다. 그런데 부모를 감시하면
    #     RSS 가 1.5MB 에 고정되고 CPU 가 0% 로 나온다. 메모리 누수도, CPU 과점유도
    #     전혀 안 보인다. 증거가 통째로 틀어진다.
    #
    # 그래서 "같은 이름의 후보 중 자손이 없는 것(= 잎)" 을 고른다.
    # 부모는 자식을 가지고 있으니 탈락하고, 실제 워커가 선택된다.
    local pid ppid candidates leaf has_child other other_ppid
    candidates=""
    for pid in $(pgrep -f "$APP_NAME" 2>/dev/null); do
        [ "$pid" = "$$" ] && continue                      # 나 자신
        [ "$pid" = "$PPID" ] && continue                   # 나를 띄운 셸
        [ -r "/proc/$pid/stat" ] || continue
        # /proc/PID/stat 의 4번째 항목이 ppid 다.
        # comm(2번째)에 공백이 들어갈 수 있어서 ')' 뒤부터 세는 것이 정석이지만,
        # 여기서는 awk 가 괄호를 포함한 토큰 하나로 세므로 $4 가 ppid 가 된다.
        candidates="$candidates $pid"
    done
    [ -z "$candidates" ] && return 1

    for pid in $candidates; do
        has_child="no"
        for other in $candidates; do
            [ "$other" = "$pid" ] && continue
            other_ppid=$(awk '{print $4}' "/proc/$other/stat" 2>/dev/null)
            if [ "$other_ppid" = "$pid" ]; then
                has_child="yes"
                break
            fi
        done
        if [ "$has_child" = "no" ]; then
            echo "$pid"
            return 0
        fi
    done

    # 전부 서로의 부모인 이상한 경우: 그냥 첫 번째를 쓴다
    echo "$candidates" | awk '{print $1}'
    return 0
}

APP_PID=$(find_app_pid)

if [ -z "$APP_PID" ]; then
    echo "Checking process '$APP_NAME'... [FAIL] (not running)"
    exit 1
fi
echo "Checking process '$APP_NAME'... [OK] (PID: $APP_PID)"

# ss -tln : TCP(-t), LISTEN(-l), 숫자 그대로(-n)
# :포트 뒤에 공백을 붙여서 15034 가 150340 에 걸리지 않게 한다
if ss -tln 2>/dev/null | grep -q ":$APP_PORT "; then
    echo "Checking port $APP_PORT... [OK]"
else
    echo "Checking port $APP_PORT... [FAIL] (not listening)"
    exit 1
fi

# ======================================================================
# 2) 상태 점검 — 경고만
# ======================================================================
echo
echo "[SECURITY CHECK]"

# 방화벽 상태를 어떻게 알아내나
#
# 문제: 'ufw status' 는 root 만 실행할 수 있다.
#       monitor.sh 는 agent-admin(일반 계정)으로 돌아간다.
#       실제로 돌려보니 방화벽이 켜져 있는데도 inactive 로 나왔다.
#
# 그래서 두 단계로 확인한다.
#   1순위  sudo -n ufw status
#          setup.sh 가 'ufw status' 딱 하나만 비밀번호 없이 허용해 둔다.
#          'sudo 전부 허용'이 아니라 명령 하나만 허용하는 것이 최소 권한이다.
#          -n 은 "비밀번호를 물어보지 말고 안 되면 바로 실패하라"는 뜻이다.
#          cron 으로 돌 때는 비밀번호를 입력할 사람이 없으므로 -n 이 필수다.
#   2순위  /etc/ufw/ufw.conf 의 ENABLED 값
#          이 파일은 644 라서 일반 계정도 읽는다.
#          단, '설정된 값'이라 '지금 돌고 있는 상태'와는 다를 수 있다.
check_firewall() {
    local out
    if command -v ufw >/dev/null 2>&1; then
        if out=$(sudo -n ufw status 2>/dev/null); then
            if echo "$out" | grep -qi "Status: active"; then echo "active"; else echo "inactive"; fi
            return
        fi
        if [ -r /etc/ufw/ufw.conf ]; then
            if grep -qi '^ENABLED=yes' /etc/ufw/ufw.conf; then echo "active"; else echo "inactive"; fi
            return
        fi
    elif command -v firewall-cmd >/dev/null 2>&1; then
        if firewall-cmd --state 2>/dev/null | grep -q "running"; then
            echo "active"
        else
            echo "inactive"
        fi
        return
    fi
    echo "unknown"
}

FIREWALL_STATUS=$(check_firewall)

case "$FIREWALL_STATUS" in
    active)   echo "Firewall... [OK] (active)" ;;
    inactive) echo "[WARNING] Firewall is inactive" ;;
    *)        echo "[WARNING] Firewall state unknown (ufw/firewall-cmd not found)" ;;
esac

# ======================================================================
# 3) 자원 수집
# ======================================================================

# --- CPU ---------------------------------------------------------------
# /proc/stat 첫 줄이 부팅 이후 누적 시간이다.
#   cpu  user nice system idle iowait irq softirq steal
# 한 번만 읽으면 '부팅 이후 평균'이라 지금 상태가 아니다.
# 그래서 1초 간격으로 두 번 읽고 그 사이의 차이로 계산한다.
read_cpu_times() {
    # awk 로 (전체 합, idle+iowait) 두 값을 뽑는다
    awk '/^cpu /{total=0; for(i=2;i<=NF;i++) total+=$i; print total, $5+$6}' /proc/stat
}

read -r TOTAL1 IDLE1 < <(read_cpu_times)
sleep 1
read -r TOTAL2 IDLE2 < <(read_cpu_times)

TOTAL_DIFF=$((TOTAL2 - TOTAL1))
IDLE_DIFF=$((IDLE2 - IDLE1))

if [ "$TOTAL_DIFF" -gt 0 ]; then
    # 사용률 = (전체 증가분 - 쉰 시간 증가분) / 전체 증가분
    # bash 는 소수 계산을 못해서 awk 에 맡긴다
    CPU_USAGE=$(awk -v t="$TOTAL_DIFF" -v i="$IDLE_DIFF" \
        'BEGIN { printf "%.1f", (t - i) * 100 / t }')
else
    CPU_USAGE="0.0"
fi

# --- MEM ---------------------------------------------------------------
# free 의 'available' 을 쓴다. 'free' 가 아니라.
# 리눅스는 남는 메모리를 캐시로 쓰기 때문에, free 만 보면 늘 부족해 보인다.
# available 은 '지금 당장 프로그램에 줄 수 있는 양'이라 실제에 가깝다.
MEM_USAGE=$(free -b | awk '/^Mem:/ { printf "%.1f", ($2 - $7) * 100 / $2 }')

# --- DISK --------------------------------------------------------------
# 루트 파티션의 Used%. 끝의 % 를 떼어 숫자만 남긴다.
DISK_USED=$(df -P / | awk 'NR==2 { gsub("%","",$5); print $5 }')

echo
echo "[RESOURCE MONITORING]"
echo "CPU Usage : ${CPU_USAGE}%"
echo "MEM Usage : ${MEM_USAGE}%"
echo "DISK Used : ${DISK_USED}%"

# ======================================================================
# 4) 임계값 경고 — 경고만, 종료하지 않는다
# ======================================================================
echo

# bash 의 [ ] 는 소수를 비교하지 못한다 (25.3 > 20 에서 오류).
# awk 가 소수를 다루므로 awk 에 물어보고 'yes' 를 돌려받는다.
over() {
    awk -v v="$1" -v t="$2" 'BEGIN { print (v > t) ? "yes" : "no" }'
}

[ "$(over "$CPU_USAGE" "$CPU_THRESHOLD")" = "yes" ] && \
    echo "[WARNING] CPU threshold exceeded (${CPU_USAGE}% > ${CPU_THRESHOLD}%)"
[ "$(over "$MEM_USAGE" "$MEM_THRESHOLD")" = "yes" ] && \
    echo "[WARNING] MEM threshold exceeded (${MEM_USAGE}% > ${MEM_THRESHOLD}%)"
[ "$(over "$DISK_USED" "$DISK_THRESHOLD")" = "yes" ] && \
    echo "[WARNING] DISK threshold exceeded (${DISK_USED}% > ${DISK_THRESHOLD}%)"

# ======================================================================
# 5) 로그 기록
# ======================================================================
mkdir -p "$LOG_DIR" 2>/dev/null

TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')

# ----------------------------------------------------------------------
# [B4-2] 감시 대상 프로세스 하나만의 CPU / MEM / RSS
# ----------------------------------------------------------------------
# ps -o %cpu,%mem,rss 는 그 PID 만 본다. free / /proc/stat 은 시스템 전체라
# "특정 프로세스가 과점유했다" 는 증거로는 쓸 수 없다.
#
# ps 의 %cpu 는 프로세스가 태어난 뒤의 평균이다. 순간값이 아니다.
# 그래서 CPU 급상승 구간을 볼 때는 이 값보다 top -b -n2 쪽을 같이 본다.
# RSS 는 순간값이라 메모리 누수 추이에는 이것만으로 충분하다.
PROC_CPU="-"
PROC_MEM="-"
PROC_RSS_MB="-"
if [ -n "$APP_PID" ] && [ -d "/proc/$APP_PID" ]; then
    read -r PROC_CPU PROC_MEM PROC_RSS_KB <<< "$(ps -p "$APP_PID" -o %cpu=,%mem=,rss= 2>/dev/null)"
    [ -n "$PROC_RSS_KB" ] && PROC_RSS_MB=$(awk -v k="$PROC_RSS_KB" 'BEGIN { printf "%.1f", k / 1024 }')
fi

LINE="[$TIMESTAMP] PROCESS:$APP_NAME PID:$APP_PID"
LINE="$LINE PROC_CPU:${PROC_CPU}% PROC_MEM:${PROC_MEM}% PROC_RSS:${PROC_RSS_MB}MB"
LINE="$LINE SYS_CPU:${CPU_USAGE}% SYS_MEM:${MEM_USAGE}% DISK_USED:${DISK_USED}% FIREWALL:${FIREWALL_STATUS}"

if ! echo "$LINE" >> "$LOG_FILE" 2>/dev/null; then
    echo "[WARNING] Cannot write log: $LOG_FILE"
    exit 0
fi

echo
echo "[INFO] Log appended: $LOG_FILE"

# ======================================================================
# 6) 로그 파일 용량 관리 — 10MB / 10개
# ======================================================================
# logrotate 를 쓰지 않고 직접 구현했다.
# logrotate 는 보통 하루에 한 번 도는데, 매분 쌓이는 로그는 그 사이에 넘칠 수 있다.
# 여기서는 기록 직후 바로 확인한다.

# stat 은 리눅스(-c)와 BSD(-f)가 옵션이 다르다. 리눅스 것을 먼저 시도한다.
SIZE=$(stat -c %s "$LOG_FILE" 2>/dev/null || stat -f %z "$LOG_FILE" 2>/dev/null || echo 0)

if [ "$SIZE" -ge "$MAX_LOG_SIZE" ]; then
    # 뒤에서부터 당긴다. monitor.log.9 -> .10 이 아니라 .9 를 지우고 .8 -> .9 순으로.
    # 앞에서부터 하면 덮어써서 다 날아간다.
    OLDEST=$((MAX_LOG_FILES - 1))
    rm -f "$LOG_FILE.$OLDEST"

    i=$((OLDEST - 1))
    while [ "$i" -ge 1 ]; do
        [ -f "$LOG_FILE.$i" ] && mv "$LOG_FILE.$i" "$LOG_FILE.$((i + 1))"
        i=$((i - 1))
    done

    mv "$LOG_FILE" "$LOG_FILE.1"
    : > "$LOG_FILE"           # 빈 파일로 새로 만든다
    echo "[INFO] Log rotated (size >= ${MAX_LOG_SIZE} bytes)"
fi

exit 0
