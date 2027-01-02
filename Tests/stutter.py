#!/usr/bin/env python3
"""Runs a test while its download tools freeze for a moment now and then, as on a virtual Mac that isn't given any time. Time limits
will be missed like that, but nothing may arrive damaged without a word.
Usage: stutter.py <longest freeze in seconds> <command> [argument...], such as: stutter.py 3 node Tests/engine/run.mjs"""
import os, random, signal, subprocess, sys, time

def tools(root):
    """Every downpour-cli below this process."""
    children, names = {}, {}
    for line in subprocess.run(['ps', '-Ao', 'pid=,ppid=,comm='], capture_output=True, text=True).stdout.splitlines():
        pid, parent, name = line.split(None, 2)
        children.setdefault(int(parent), []).append(int(pid)); names[int(pid)] = name
    found, todo = [], [root]
    while todo:
        pid = todo.pop(); todo += children.get(pid, [])
        if names.get(pid, '').endswith('downpour-cli'): found.append(pid)
    return found

def tell(pids, what):
    for pid in pids:
        try: os.kill(pid, what)
        except OSError: pass

longest, test = float(sys.argv[1]), subprocess.Popen(sys.argv[2:])
while test.poll() is None:
    time.sleep(random.uniform(0.05, 1.2))
    some = [pid for pid in tools(test.pid) if random.random() < 0.6]
    tell(some, signal.SIGSTOP); time.sleep(random.uniform(0.2, max(0.2, longest))); tell(some, signal.SIGCONT)
sys.exit(test.returncode)
