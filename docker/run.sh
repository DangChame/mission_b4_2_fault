#!/bin/bash
# 컨테이너를 만들고 agent-admin 계정으로 들어간다.
#
# -v "$REPO":/work   이 저장소를 컨테이너 /work 로 연결한다. 맥에서 고치면 바로 반영된다.
# -u agent-admin     root 가 아닌 계정으로 들어간다 (Boot Sequence 1단계 때문에)
# --memory           컨테이너 전체 메모리 상한. 누수가 호스트까지 번지지 않게 한다.
#
# --privileged 는 필요 없다. B4-2 는 방화벽을 건드리지 않는다.
set -e
REPO="$(cd "$(dirname "$0")/.." && pwd)"

docker build -t agent-fault-lab "$REPO/docker"

docker run -it --rm \
    --name agent-fault-lab \
    --memory 1g \
    -u agent-admin \
    -w /work \
    -v "$REPO":/work \
    agent-fault-lab "$@"
