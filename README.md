# scx_straggler: straggler-aware scheduling for spin-barrier thread pools

This is my CSE 506 (Fall 2026) project at Stony Brook University. scx_straggler is a sched_ext
scheduler for Linux 7.3. It follows the barriers of llama.cpp's thread pool through a uprobe on
`ggml_barrier()`. When the kernel preempts one thread of the pool, the other threads spin at the
barrier until that straggler runs again. scx_straggler dispatches a queued straggler first (D) and
ends the time slice of a thread that spins while a straggler of its pool waits for a CPU (T).

- Report: [`report/report.pdf`](report/report.pdf)
- Demo video: ZOOM_LINK_HERE

## What is in this repository

| Path | Contents |
|---|---|
| `scheduler/` | `scx_straggler.bpf.c` (the BPF scheduler) and `scx_straggler.c` (the loader), both started from `scx_simple` in the Linux 7.3 tree |
| `harness/` | My experiment harness: `run_matrix.sh` (throughput runs), `mech.sh` (perf sched and bpftrace mechanism runs), the matrix and setup files for every experiment in the report, `summarize.py` and `analysis.py`, the checks I ran before measuring (`sxcheck.sh`, `c5check.sh`), `demo.sh`, and `hostmon.ps1`, which logged Windows activity on the host |
| `results/` | The results of every session in the report: `runs/<experiment>-<date>-<time>/` (results.csv, run.log, summary.txt), `mech-*/` (mechanism runs), the host logs `hostmon-*.csv`, and the per-run raw files (llama-bench output, perf and bpftrace logs) in three `raw-*.tar.gz` archives |
| `report/` | The report's LaTeX source and the scripts that recompute every number in it from `results/` |

## What I ran it on

- Host: AMD Ryzen 7 5800XT (8 cores), DDR4-2666, Windows with VMware Workstation.
- Guest: 8 vCPUs, 16 GB, with VMware's process restricted to one logical CPU per physical core.
  Ubuntu 26.10 with its stock kernel 7.3.0-10-generic (sched_ext enabled, HZ=1000, EEVDF base
  slice 2.8 ms). I boot with `possible_cpus=8`, because VMware advertises extra hot-plug CPU slots
  and scx_bpfland needs the number of possible CPUs to equal the number present.
- `results/records/` holds a snapshot of the kernel configuration, scheduler settings and tool
  versions for each session (`harness/record.sh` writes them).
- clang 22.1.8, bpftool 7.8.0, cargo 1.97.1.
- llama.cpp at commit `a4d4f2fd`, scx at commit `5d5ebf50`, stress-ng for the background load.

Any machine with 8 CPUs and a Linux 7.3 kernel with sched_ext should work. Absolute speeds depend on
the machine; the gaps between schedulers are what the report is about.

## Build

Run the commands below from the root of this repository. The scripts expect everything under one home directory, `H` (on my VM, `/home/optimumpride`). Pass
your own home as `H=$HOME` when you run them, as shown below. The layout:

```
~/linux-7.3/tools/sched_ext/build/bin/scx_straggler
~/llama.cpp/build-noomp/   llama.cpp without OpenMP (spin barrier); used for most experiments
~/llama.cpp/build-omp/     llama.cpp with OpenMP (llama.cpp's default)
~/scx/target/release/      scx_cosmos, scx_layered, scx_lavd, scx_bpfland (baselines)
~/models/                  the two GGUF models
~/layered-infer.json       my scx_layered configuration (copy it from harness/)
~/record.sh                optional: saves a snapshot of the setup per session (copy it from harness/)
```

**Packages** (Ubuntu 26.10):

```
sudo apt install build-essential clang llvm pahole libelf-dev zlib1g-dev cmake git tmux \
                 stress-ng python3 bpftrace linux-tools-$(uname -r)
```

**1. The scheduler.** It builds inside the kernel's `tools/sched_ext` directory, next to `scx_simple`:

```
git clone --depth 1 --branch v7.3 https://github.com/torvalds/linux ~/linux-7.3
cp scheduler/scx_straggler.bpf.c scheduler/scx_straggler.c ~/linux-7.3/tools/sched_ext/
make -C ~/linux-7.3/tools/sched_ext -j"$(nproc)" c-sched-targets="scx_simple scx_straggler"
```

Setting `c-sched-targets` on the command line adds scx_straggler to the Makefile's list of example
schedulers without editing the Makefile. The binaries land in
`~/linux-7.3/tools/sched_ext/build/bin/`. In my own kernel tree, scx_straggler grew in four commits:
an unchanged copy of scx_simple, the barrier uprobe and arrival counting, the week-2
policy, and the queued-straggler correction.

**2. llama.cpp**, in two builds:

```
git clone https://github.com/ggml-org/llama.cpp ~/llama.cpp
cd ~/llama.cpp && git checkout a4d4f2fd
cmake -B build-noomp -DCMAKE_BUILD_TYPE=Release -DGGML_OPENMP=OFF && cmake --build build-noomp -j"$(nproc)"
cmake -B build-omp   -DCMAKE_BUILD_TYPE=Release -DGGML_OPENMP=ON  && cmake --build build-omp   -j"$(nproc)"
cd -
```

The uprobe reads the thread count from `struct ggml_threadpool` at byte offset 104 (`n_graph`),
which I checked with pahole for commit `a4d4f2fd`. For another llama.cpp commit, check the offset
on a build with debug information and pass it as the loader's last argument:

```
pahole -C ggml_threadpool ~/llama.cpp/build-noomp/bin/libggml-cpu.so | grep n_graph
```

**3. The sched_ext baselines** (only needed for the comparison experiments):

```
git clone https://github.com/sched-ext/scx ~/scx
cd ~/scx && git checkout 5d5ebf50 && cargo build --release
cd - && cp harness/layered-infer.json harness/record.sh ~/
```

**4. The models**, into `~/models/`:

- `Qwen2.5-7B-Instruct-Q4_K_M.gguf` (4,683,074,240 bytes), SHA256
  `65b8fcd92af6b4fefa935c625d1ac27ea29dcb6ee14589c55a8f115ceaaa1423`
- `Llama-3.2-3B-Instruct-Q4_K_M.gguf` (2,019,377,696 bytes), SHA256
  `6c1a2b41161032677be168d354123594c0e6e67d2b9227c84f296ad037c728ff`, from
  https://huggingface.co/bartowski/Llama-3.2-3B-Instruct-GGUF

## Quick check: the demo (about 2 minutes)

```
sudo bash harness/demo.sh
```

It starts two CPU hogs and runs llama-bench (8 threads, pp128 and tg16) under EEVDF, then loads
scx_straggler and runs the same benchmark again, and prints scx_straggler's counters at the end.
On my VM, prefill went from about 30 to about 51 tokens/s and decode from about 0.6 to about
2.75 tokens/s.

To watch the scheduler's debug output at the same time, run this in a second terminal:

```
sudo cat /sys/kernel/tracing/trace_pipe | grep straggler
```

## Running the scheduler by hand

```
sudo ~/linux-7.3/tools/sched_ext/build/bin/scx_straggler -m DT -s 1000 \
     ~/llama.cpp/build-noomp/bin/libggml-cpu.so
```

Options: `-m` picks the policy (`DT`, `D`, `T`, or `none`, which keeps the probe and the accounting
but turns the policy off); `-s` sets the slice in microseconds (all my experiments use 1000);
`-l` sets the lag bound in microseconds (default 20000); `-p` attaches only the uprobe and leaves
EEVDF in charge, which measures the probe's own cost. The loader prints its counters every second;
Ctrl+C unloads the scheduler. `cat /sys/kernel/sched_ext/state` shows `enabled` while it runs.

## Reproducing the results in the report

Run every experiment inside tmux (`tmux new -s runs`). `run_matrix.sh` refuses to start outside
tmux or while another scheduler is loaded, waits until the machine has been up for 15 minutes,
pauses systemd timers during the session, loads each scheduler fresh for every run, checks the
kernel log for ejections, and writes `~/runs/<experiment>-<date>-<time>/` with `results.csv` and
`summary.txt`. The order of runs is shuffled with a fixed seed, so it is the same every time.

| Report | Command (from the repository root) | Runs |
|---|---|---|
| Table 1, changing load (§4.2, §4.3) | `sudo H=$HOME bash harness/run_matrix.sh harness/sweep.matrix 5` | 340 |
| scx_lavd and scx_bpfland at two hogs | `sudo H=$HOME bash harness/run_matrix.sh harness/decisive.matrix 3` | 87 |
| Fewer-threads references, second model (§4.4) | `sudo H=$HOME bash harness/improve.sh` | 230 |
| Table 2, OpenMP waiting (§4.5) | `sudo H=$HOME bash harness/run_matrix.sh harness/omp.matrix 5`, then `sudo H=$HOME bash harness/batch2.sh` | 180 + 185 |
| Table 3, mechanism (§5) | `sudo H=$HOME bash harness/mech.sh` | 50 + probe-cost pairs |
| skew_tick test (§5) | `sudo H=$HOME bash harness/skewtest.sh`, once with a normal boot and once booted with `skew_tick=1` | 45 + 20 each |

`improve.sh` runs `dref.matrix` and then `m2.matrix` with the second model; `batch2.sh` runs
`b2.matrix` (spin counts and the 0.3 ms EEVDF slice) and the mechanism subset in `mech2.setups`;
`skewtest.sh` names its session `skewoff` or `skewon` from `/proc/cmdline`. The main sweep takes
about 6 hours and the OpenMP sweep about 3.

To boot with `skew_tick=1` on Ubuntu and undo it afterwards:

```
echo 'GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT skew_tick=1"' | \
    sudo tee /etc/default/grub.d/99-skewtick.cfg
sudo update-grub && sudo reboot          # check: cat /proc/cmdline
sudo rm /etc/default/grub.d/99-skewtick.cfg && sudo update-grub && sudo reboot
```

**Host noise.** On a VM, activity on the host shows up in the results. I ran
`harness/hostmon.ps1` in an administrator PowerShell on the Windows host during every session; it
logs other host activity every 15 seconds, and `analysis.py` leaves out any run during which another
host process used more than 30% of a CPU. Without hostmon logs, `analysis.py` keeps every run and
says so.

## Recomputing the numbers in the report

`results/` holds my sessions as the VM wrote them; the analysis needs only the files outside the
archives (`tar xzf results/raw-runs.tar.gz -C results` and the same for the other two restore the
per-run raw files). From the repository root:

```
python3 harness/analysis.py results          # exclusions, probe check, per-token model, ablation, ...
cd report
python3 nums.py                              # every number the report uses -> nums.json
python3 gen_tables.py                        # Tables 1-3 as LaTeX, straight from nums.json
python3 check_claims.py                      # compares the numbers in the text with nums.json
latexmk -pdf report.tex
```

To analyse your own sessions, copy `~/runs/*` and `~/mech-*` into a directory laid out like
`results/` and pass it to `analysis.py`.

## Known limitations

The scheduler has no `ops.dequeue`, so a pool member that leaves a queue without running (exit or
affinity change while queued) would leak the queued count; the pool map holds 64 pools keyed by the
pool's address, without a process ID; and one debug `bpf_printk` (1 in 64 straggler runs) remains in
`ops.running`. None of these affect a single llama.cpp process per scheduler instance, which is how
every experiment ran. The report discusses these and the limits of the evaluation.

## Credits

scx_straggler starts from `scx_simple` (Meta Platforms, Tejun Heo and David Vernet; GPL-2.0) in the
Linux 7.3 tree. The barrier tracking, the queue accounting, the D and T policy, the runtime-based
charging, the lag bound and the loader options are mine, as are the harness and the analysis
scripts. The baselines come from the sched-ext/scx repository, and the workload is llama.cpp's
llama-bench. The scheduler is licensed under GPL-2.0, like scx_simple.
