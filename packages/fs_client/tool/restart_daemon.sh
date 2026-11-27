#!/bin/sh
# 在远端重启守护进程，并打印状态。
pkill -f 'fs-agent' 2>/dev/null
sleep 1
rm -rf /root/.finalshell
mkdir -p /root/.finalshell/run
nohup /tmp/fstest/fs-agent --daemon aaaa1111bbbb2222 --grace 300 \
  --run /root/.finalshell/run > /tmp/fstest/d.log 2>&1 < /dev/null &
sleep 2
echo "socket: $(ls /root/.finalshell/run/)"
