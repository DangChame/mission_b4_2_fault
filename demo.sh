#!/bin/bash
#
# demo.sh — 평가 때 보여줄 것을 순서대로 돌린다. (맥에서 실행)
#
#   bash demo.sh            장애 3종을 짧게 한 바퀴
#   bash demo.sh oom        하나만
#
# 미리 해둘 것
#   1) brew install colima docker
#   2) 과정에서 받은 agent-app-leak.zip 을 풀어서 vendor/ 에 넣기
#        unzip ~/Desktop/agent-app-leak.zip -d /tmp/agentzip
#        mkdir -p vendor && cp /tmp/agentzip/agent-leak-app-* vendor/
#        chmod +x vendor/agent-leak-app-*

set -u
cd "$(dirname "$0")"
REPO="$(pwd)"
WHICH="${1:-all}"

if ! ls vendor/agent-leak-app-* >/dev/null 2>&1; then
    echo "[ERROR] vendor/ 에 제공 바이너리가 없습니다."
    echo "        unzip ~/Desktop/agent-app-leak.zip -d /tmp/agentzip"
    echo "        mkdir -p vendor && cp /tmp/agentzip/agent-leak-app-* vendor/"
    echo "        chmod +x vendor/agent-leak-app-*"
    exit 2
fi

echo "## colima 확인"
if ! colima status >/dev/null 2>&1; then
    echo "   꺼져 있습니다. 켭니다 (30초쯤 걸립니다)..."
    colima start --cpu 2 --memory 4 || exit 1
else
    echo "   이미 켜져 있습니다."
fi

echo "## 이미지 빌드"
docker build -q -t agent-fault-lab docker/ >/dev/null || exit 1
echo "   완료"

run() {
    local label="$1" desc="$2"; shift 2
    echo
    echo "################################################################"
    echo "## $label — $desc"
    echo "################################################################"
    docker run --rm --memory 1g --cpus 2 -u agent-admin -w /work -v "$REPO":/work \
        "$@" agent-fault-lab bash bin/scenario.sh "$label" 2>&1 | tail -26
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
echo "## 증거 위치"
ls -d evidence/*/ 2>/dev/null | sed 's/^/   /'
echo
echo "## 데드락 스레드 상태 (핵심 증거)"
tail -12 evidence/dl_before/result.txt 2>/dev/null || echo "   (dl 시나리오를 안 돌렸습니다)"
echo
echo "끝. colima 는 'colima stop' 으로 내립니다."
