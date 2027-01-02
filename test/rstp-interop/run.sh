# usage: run.sh <openwatt>   on a throwaway machine, as root
cd "$(dirname "$0")"; uname -r
sysctl -qw net.bridge.bridge-nf-call-iptables=0 net.bridge.bridge-nf-call-ip6tables=0 2>/dev/null
printf '#!/bin/sh\ncase "$1" in br-r*) exit 0;; esac\nexit 1\n' > /sbin/bridge-stp; chmod +x /sbin/bridge-stp    # leaves these bridges to mstpd
ip netns add warm-up; mstpd -d -v 2 > mstpd.log 2>&1 & sleep 1
i=0; for s in "stp ow" "stp peer" "rstp ow" "rstp peer" "88b5"; do [ "$s" != 88b5 ] || { export FRAME=88b5; s="rstp ow"; }; python3 interop.py "$1" $s > "out$i" 2>&1 & eval p$i=$!; i=$((i+1)); done
bad=0; for i in 0 1 2 3 4; do eval wait \$p$i || bad=1; echo "=== $i"; cat out$i; done
echo "=== mstpd"; tail -20 mstpd.log
echo "=== summary"; grep -hE "ok  |FAIL" out?; exit $bad
