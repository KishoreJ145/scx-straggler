   #!/bin/bash
   # record.sh - save one reproducibility record per session
   mkdir -p ~/records
   out=~/records/record-$(date +%Y%m%d-%H%M).txt
   {
     echo "== date"; date -Is
     echo "== kernel"; uname -r; cat /proc/version_signature
     echo "== config"; grep -E '^CONFIG_(SCHED_CLASS_EXT|DEBUG_INFO_BTF|BPF_JIT|UPROBES|HZ|PREEMPT_DYNAMIC|PREEMPT_LAZY|SCHED_CACHE)=' /boot/config-$(uname -r)
     echo "== sched (base_slice_ns, preempt)"; sudo cat /sys/kernel/debug/sched/base_slice_ns /sys/kernel/debug/sched/preempt
     echo "== sched features"; sudo cat /sys/kernel/debug/sched/features
     echo "== sched_ext state"; cat /sys/kernel/sched_ext/state
     echo "== cpu and memory"; lscpu | grep -E '^(CPU\(s\)|Thread|Core|Model name)'; free -h | head -2
     echo "== tools"; gcc --version | head -1; clang --version | head -1; rustc --version; bpftrace --version; bpftool version | head -1
     echo "== repos"; for r in ~/linux-7.3 ~/scx ~/llama.cpp; do [ -d "$r/.git" ] && echo "$r $(git -C "$r" rev-parse --short HEAD)"; done
     echo "== held packages"; apt-mark showhold
     echo "== host (from ~/records/host.txt)"; cat ~/records/host.txt 2>/dev/null
   } > "$out" 2>&1
   echo "saved $out"
echo "== cmdline"; cat /proc/cmdline
