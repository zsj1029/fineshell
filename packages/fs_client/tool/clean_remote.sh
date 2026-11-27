#!/bin/sh
# 彻底清掉测试留下的东西。
for pid in $(ps -eo pid,cmd | grep 'fs-agent' | grep -v grep | cut -d' ' -f1); do
  kill -9 "$pid" 2>/dev/null
done
sleep 1
rm -rf /root/.finalshell
rm -rf /root/.fs-feature-* 2>/dev/null
rm -f /tmp/fstest/sock_probe.py /tmp/fstest/start_daemon.sh /tmp/fstest/*.log 2>/dev/null
echo "remaining agents: $(ps aux | grep 'fs-agent' | grep -vc grep)"
echo "tmp contents:"
ls /tmp/fstest/
