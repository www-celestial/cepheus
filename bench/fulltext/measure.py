#!/usr/bin/env python3
"""Run a command and print what it cost (Python 3 standard library only):
  measure.py [--pids FILE] [--cap DIR BYTES] -- CMD ...
prints, after the command's own output, one line:
  measure wall_s W peak_rss_mb R server_hwm_mb S load1_mean L load1_max M
wall_s: the wall clock of CMD; peak_rss_mb: the peak resident set of the largest process CMD ran (getrusage
RUSAGE_CHILDREN, the kernel's ru_maxrss); server_hwm_mb: with --pids FILE (one pid a line, read when CMD ends), the
sum of the VmHWM (peak resident set) of those processes, for a server that CMD only talks to; load1_*: the 1-minute
load average of the machine, read every 5 s while CMD runs (mean and max), to say how busy the machine was.
--cap: every 10 s, the disk used under DIR; above BYTES, CMD and the --pids processes are killed ("capped" printed):
a guard for a disk budget."""
import os, resource, signal, subprocess, sys, threading, time


def used(d):
    n = 0
    for root, _, files in os.walk(d):
        for f in files:
            try:
                n += os.lstat(os.path.join(root, f)).st_blocks * 512
            except OSError:
                pass
    return n


def server_pids(path):
    try:
        return [int(p) for p in open(path).read().split()]
    except OSError:
        return []


def main(a):
    pids, cap = None, None
    while a[:1] in (['--pids'], ['--cap']):
        if a[0] == '--pids':
            pids, a = a[1], a[2:]
        else:
            cap, a = (a[1], int(a[2])), a[3:]
    if a[:1] != ['--']:
        sys.exit(__doc__)
    loads, stop = [], threading.Event()

    capped = []

    def sample():
        i = 0
        while True:
            with open('/proc/loadavg') as f:
                loads.append(float(f.read().split()[0]))
            if cap and i % 2 == 0 and used(cap[0]) > cap[1]:
                capped.append(used(cap[0]))
                for p in ([proc.pid] + (server_pids(pids) if pids else [])):
                    try:
                        os.kill(p, signal.SIGKILL)
                    except OSError:
                        pass
                return
            i += 1
            if stop.wait(5):
                return

    t0 = time.monotonic()
    proc = subprocess.Popen(a[1:])
    t = threading.Thread(target=sample, daemon=True)
    t.start()
    rc = proc.wait()
    wall = time.monotonic() - t0
    stop.set()
    t.join()
    rss = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss / 1024
    hwm = 0.0
    if pids:
        for p in open(pids).read().split():
            try:
                for line in open(f'/proc/{p}/status'):
                    if line.startswith('VmHWM:'):
                        hwm += int(line.split()[1]) / 1024
            except OSError:
                pass
    print(f'measure wall_s {wall:.2f} peak_rss_mb {rss:.0f} server_hwm_mb {hwm:.0f} '
          f'load1_mean {sum(loads) / len(loads):.2f} load1_max {max(loads):.2f}'
          + (f' capped {capped[0]} bytes used under {cap[0]}' if capped else ''), flush=True)
    sys.exit(rc)


if __name__ == '__main__':
    main(sys.argv[1:])
