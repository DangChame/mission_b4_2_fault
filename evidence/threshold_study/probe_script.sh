cd /Users/cchoi/codyssey/mission_b4_2_fault
for L in 250 256 260; do
  echo "########## MEMORY_LIMIT=$L"
  docker run --rm --memory 1g --cpus 2 -u agent-admin -w /work -v "$PWD":/work agent-fault-lab bash -c "
    mkdir -p ~/agent/upload_files ~/agent/api_keys ~/agent/logs
    echo -n agent_api_key_test > ~/agent/api_keys/secret.key
    export AGENT_HOME=~/agent AGENT_PORT=15034 AGENT_UPLOAD_DIR=~/agent/upload_files \
      AGENT_KEY_PATH=~/agent/api_keys AGENT_LOG_DIR=~/agent/logs \
      MEMORY_LIMIT=$L CPU_MAX_OCCUPY=10 MULTI_THREAD_ENABLE=false
    /work/vendor/agent-leak-app-arm64 > /tmp/o.log 2>&1 &
    P=\$!
    for i in \$(seq 1 70); do sleep 1; kill -0 \$P 2>/dev/null || break; done
    if kill -0 \$P 2>/dev/null; then kill -9 \$P 2>/dev/null; R='70s 생존'; else wait \$P; R=\"죽음 exit=\$?\"; fi
    echo \"  결과: \$R\"
    echo -n '  Resource Check MEMORY 줄: '; grep 'MEMORY ' /tmp/o.log | head -1
    echo -n '  Heap 최고: '; grep -oE 'Current Heap: [0-9]+MB' /tmp/o.log | grep -oE '[0-9]+' | sort -n | tail -1
    echo -n '  Heap 수열: '; grep -oE 'Current Heap: [0-9]+MB' /tmp/o.log | grep -oE '[0-9]+' | tr '\n' ' '
    echo
    C=\$(grep -c CRITICAL /tmp/o.log); echo \"  CRITICAL 줄 수: \$C\"
    grep CRITICAL /tmp/o.log | sed 's/^/    /'
  " 2>&1
  echo
done
