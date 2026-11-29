# 미션 B4-2 실습용 Ubuntu 22.04
#
# 이 과제는 리눅스가 필요하다. macOS 에는 /proc 이 없고, free / ps -L / top -H 가 다르다.
# 과제 PDF 6번도 "로컬 또는 격리된 환경(Docker 컨테이너 등)에서 실행을 권장" 이라고 한다.
#
# B4-1 의 Dockerfile 과 거의 같다. 차이는
#   - ufw / openssh-server 를 뺐다. B4-2 는 방화벽·SSH 를 보지 않으므로 --privileged 가 필요 없다.
#   - iproute2 는 남긴다. monitor.sh 의 포트 Health Check 가 ss 명령을 쓴다.
#     처음에 이걸 빼서 포트 검사가 계속 [FAIL] 로 떨어지고 관제 로그가 한 줄도 안 쌓였다.
#   - top -H, ps -L 을 쓰려고 procps 를 그대로 둔다.

FROM ubuntu:22.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
        python3 \
        procps \
        iproute2 \
        sudo \
        less \
        vim \
    && rm -rf /var/lib/apt/lists/*

# root 로는 앱이 뜨지 않는다 (Boot Sequence 1단계). 일반 계정을 만들어 둔다.
RUN useradd -m -s /bin/bash agent-admin

WORKDIR /work
CMD ["/bin/bash"]
