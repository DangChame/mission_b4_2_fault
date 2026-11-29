#!/bin/bash
#
# demo.sh — 평가 때 보여줄 것을 순서대로 돌린다.
#
#   bash demo.sh           장애 3종을 짧게 한 바퀴 (Docker 필요, 약 2분)
#   bash demo.sh oom       하나만
#   bash demo.sh --show    Docker 없이, 저장소에 들어 있는 증거만 보여준다
#
# 공용 컴퓨터에서 돌릴 때
#   제공 바이너리는 저장소 vendor/ 에 들어 있습니다. 따로 받을 것이 없습니다.
#   Docker(또는 colima)만 있으면 됩니다. 없으면 --show 로 기록된 증거를 보여주세요.
#   바이너리는 리눅스 ELF 라서 macOS 에서 직접 실행되지 않습니다. 컨테이너가 필요합니다.

set -u
cd "$(dirname "$0")"
REPO="$(pwd)"
WHICH="${1:-all}"

# ----------------------------------------------------------------------
# --show : Docker 없이 기록된 증거만 보여준다
# ----------------------------------------------------------------------
if [ "$WHICH" = "--show" ] || [ "$WHICH" = "show" ]; then
    echo "################################################################"
    echo "## 저장소에 기록된 실행 증거 (제공 바이너리로 돌린 것)"
    echo "################################################################"
    for d in oom_before oom_after cpu_before cpu_after dl_before dl_after; do
        [ -d "evidence/$d" ] || continue
        echo
        echo "===== $d ====="
        grep -E "MEMORY_LIMIT|CPU_MAX_OCCUPY|MULTI_THREAD_ENABLE" "evidence/$d/env.txt" 2>/dev/null | sed 's/^/  /'
        grep -E "^elapsed|^exit code|^samples" "evidence/$d/result.txt" 2>/dev/null | sed 's/^/  /'
        echo "  -- 앱 로그 마지막 3줄"
        tail -3 "evidence/$d/app.log" 2>/dev/null | sed 's/^/     /'
        echo "  -- 관제 첫 줄 / 마지막 줄"
        head -1 "evidence/$d/monitor.log" 2>/dev/null | sed 's/^/     /'
        tail -1 "evidence/$d/monitor.log" 2>/dev/null | sed 's/^/     /'
    done
    echo
    echo "################################################################"
    echo "## 데드락 스레드 상태 (핵심 증거)"
    echo "################################################################"
    tail -14 evidence/dl_before/result.txt 2>/dev/null | sed 's/^/  /'
    echo
    echo "리포트: reports/01_OOM.md, 02_CPU.md, 03_DEADLOCK.md, 04_BONUS_SCHEDULING.md"
    exit 0
fi

# ----------------------------------------------------------------------
# 바이너리 확인
# ----------------------------------------------------------------------
if ! ls vendor/agent-leak-app-* >/dev/null 2>&1; then
    echo "[ERROR] vendor/ 에 제공 바이너리가 없습니다. 저장소에 포함되어 있어야 합니다."
    echo "        git clone 으로 받았다면 vendor/agent-leak-app-arm64 와 -x86 이 있어야 합니다."
    exit 2
fi
chmod +x vendor/agent-leak-app-* 2>/dev/null

# ----------------------------------------------------------------------
# Docker 확인
# ----------------------------------------------------------------------
if ! command -v docker >/dev/null 2>&1; then
    cat <<MSG
[ERROR] docker 명령이 없습니다.

이 과제는 리눅스가 필요합니다. 제공 바이너리는 리눅스 ELF 라서 macOS 에서 직접 안 돕니다.

  설치:  brew install colima docker && colima start --cpu 2 --memory 4

Docker 를 쓸 수 없는 컴퓨터라면 기록된 증거로 대신 보여주세요.

  bash demo.sh --show
MSG
    exit 2
fi

if ! docker info >/dev/null 2>&1; then
    echo "## Docker 가 응답하지 않습니다. colima 를 켜 봅니다..."
    if command -v colima >/dev/null 2>&1; then
        colima start --cpu 2 --memory 4 || { echo "[ERROR] colima 시작 실패. 'bash demo.sh --show' 를 쓰세요."; exit 1; }
    else
        echo "[ERROR] Docker Desktop 을 켜거나 colima 를 설치하세요. 아니면 'bash demo.sh --show'."
        exit 1
    fi
fi

echo "## 이미지 빌드 (처음 한 번만 오래 걸립니다)"
docker build -q -t agent-fault-lab docker/ >/dev/null || exit 1
echo "   완료"

run() {
    local label="$1" desc="$2"; shift 2
    echo
    echo "################################################################"
    echo "## $label"
    echo "## $desc"
    echo "################################################################"
    docker run --rm --memory 1g --cpus 2 -u agent-admin -w /work -v "$REPO":/work \
        "$@" agent-fault-lab bash bin/scenario.sh "$label" 2>&1 | tail -30
    echo
    read -r -p "[Enter] 다음..." _ || true
}

if [ "$WHICH" = "all" ] || [ "$WHICH" = "oom" ]; then
    run oom_before "메모리 누수 → MemoryGuard 가 SIGKILL (MEMORY_LIMIT=128)" \
        -e MEMORY_LIMIT=128 -e CPU_MAX_OCCUPY=10 -e MULTI_THREAD_ENABLE=false \
        -e SCENARIO_MAX_SECONDS=40 -e SCENARIO_SAMPLE_INTERVAL=3
fi

if [ "$WHICH" = "all" ] || [ "$WHICH" = "cpu" ]; then
    run cpu_before "CPU 과점유 → CpuWorker 가 SIGTERM (CPU_MAX_OCCUPY=100)" \
        -e MEMORY_LIMIT=512 -e CPU_MAX_OCCUPY=100 -e MULTI_THREAD_ENABLE=false \
        -e SCENARIO_MAX_SECONDS=45 -e SCENARIO_SAMPLE_INTERVAL=4
fi

if [ "$WHICH" = "all" ] || [ "$WHICH" = "dl" ]; then
    run dl_before "교착상태 → 프로세스는 살아 있고 로그만 멈춤 (MULTI_THREAD_ENABLE=true)" \
        -e MEMORY_LIMIT=512 -e CPU_MAX_OCCUPY=10 -e MULTI_THREAD_ENABLE=true \
        -e SCENARIO_MAX_SECONDS=35 -e SCENARIO_SAMPLE_INTERVAL=5
fi

echo
echo "## 데드락 스레드 상태 (핵심 증거 — 세 스레드 전부 futex_wait_queue)"
tail -14 evidence/dl_before/result.txt 2>/dev/null | sed 's/^/  /' || echo "   (dl 시나리오를 안 돌렸습니다)"
echo
echo "## 증거 위치"
ls -d evidence/*/ 2>/dev/null | sed 's/^/   /'
echo
echo "끝. colima 를 내리려면: colima stop"
