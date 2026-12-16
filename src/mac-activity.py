#!/usr/bin/env python3
"""Compact live Wi-Fi, CPU, memory, and disk-write dashboard for macOS."""

import ctypes as C
import argparse
import csv
import curses
from collections import defaultdict, deque
import os
import heapq
import json
import re
import queue
import shutil
import struct
import signal
import subprocess
import sys
import threading
import time

libproc = C.CDLL("/usr/lib/libproc.dylib")
libproc.proc_listallpids.argtypes = [C.c_void_p, C.c_int]
libproc.proc_pid_rusage.argtypes = [C.c_int, C.c_int, C.c_void_p]
libproc.proc_name.argtypes = [C.c_int, C.c_void_p, C.c_uint32]


mach = C.CDLL("/usr/lib/libSystem.B.dylib")
mach.mach_host_self.restype = C.c_uint
mach.host_processor_info.argtypes = [
    C.c_uint, C.c_int, C.POINTER(C.c_uint),
    C.POINTER(C.POINTER(C.c_uint)), C.POINTER(C.c_uint),
]
mach.vm_deallocate.argtypes = [C.c_uint, C.c_void_p, C.c_size_t]
mach.host_statistics64.argtypes = [C.c_uint, C.c_int, C.c_void_p, C.POINTER(C.c_uint)]
mach.mach_timebase_info.argtypes = [C.c_void_p]
timebase = (C.c_uint * 2)()
tick_to_ns = timebase[0] / timebase[1] if mach.mach_timebase_info(timebase) == 0 else 1.0
task_port = C.c_uint.in_dll(mach, "mach_task_self_").value
host_port = mach.mach_host_self()
locale = dict(os.environ, LC_ALL="C")

iokit = C.CDLL("/System/Library/Frameworks/IOKit.framework/IOKit")
cf = C.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
iokit.IOServiceMatching.argtypes = [C.c_char_p]
iokit.IOServiceMatching.restype = C.c_void_p
iokit.IOServiceGetMatchingServices.argtypes = [C.c_uint, C.c_void_p, C.POINTER(C.c_uint)]
iokit.IOIteratorNext.argtypes = [C.c_uint]
iokit.IOIteratorNext.restype = C.c_uint
iokit.IOObjectRelease.argtypes = [C.c_uint]
iokit.IORegistryEntryCreateCFProperty.argtypes = [C.c_uint, C.c_void_p, C.c_void_p, C.c_uint]
iokit.IORegistryEntryCreateCFProperty.restype = C.c_void_p
cf.CFStringCreateWithCString.argtypes = [C.c_void_p, C.c_char_p, C.c_uint]
cf.CFStringCreateWithCString.restype = C.c_void_p
cf.CFDictionaryGetValue.argtypes = [C.c_void_p, C.c_void_p]
cf.CFDictionaryGetValue.restype = C.c_void_p
cf.CFNumberGetValue.argtypes = [C.c_void_p, C.c_long, C.c_void_p]
cf.CFNumberGetValue.restype = C.c_bool
cf.CFRelease.argtypes = [C.c_void_p]


class VMStatistics(C.Structure):
    _fields_ = [
        ("page_counts", C.c_uint * 3),
        ("wired", C.c_uint),
        ("events", C.c_uint64 * 9),
        ("purgeable", C.c_uint),
        ("speculative", C.c_uint),
        ("compression_events", C.c_uint64 * 4),
        ("compressed", C.c_uint),
        ("throttled", C.c_uint),
        ("external", C.c_uint),
        ("internal", C.c_uint),
        ("uncompressed", C.c_uint64),
    ]


def memory_used():
    stats = VMStatistics()
    count = C.c_uint(C.sizeof(stats) // C.sizeof(C.c_int))
    if mach.host_statistics64(host_port, 4, C.byref(stats), C.byref(count)):
        return "unavailable"
    pages = max(0, stats.internal - stats.purgeable) + stats.wired + stats.compressed
    return f"{pages * os.sysconf('SC_PAGE_SIZE') / 2**30:.2f} GiB used"


class DiskSampler:
    def __init__(self):
        self.keys = [cf.CFStringCreateWithCString(None, key, 0x08000100)
                     for key in (b"Statistics", b"Bytes (Read)", b"Bytes (Write)")]
        self.previous = None
        self.rates = None

    def close(self):
        for key in self.keys:
            if key:
                cf.CFRelease(key)

    def sample(self):
        self.rates = None
        iterator = C.c_uint()
        if iokit.IOServiceGetMatchingServices(
            0, iokit.IOServiceMatching(b"IOBlockStorageDriver"), C.byref(iterator)
        ):
            return [("plain", "unavailable")]
        counts = [0, 0]
        found = False
        try:
            while service := iokit.IOIteratorNext(iterator):
                stats = iokit.IORegistryEntryCreateCFProperty(service, self.keys[0], None, 0)
                iokit.IOObjectRelease(service)
                if not stats:
                    continue
                try:
                    for index, key in enumerate(self.keys[1:]):
                        number = cf.CFDictionaryGetValue(stats, key)
                        value = C.c_int64()
                        if number and cf.CFNumberGetValue(number, 4, C.byref(value)):
                            counts[index] += value.value
                            found = True
                finally:
                    cf.CFRelease(stats)
        finally:
            iokit.IOObjectRelease(iterator)
        before, self.previous = self.previous, (time.monotonic(), counts) if found else None
        if not found:
            return [("plain", "unavailable")]
        if not before or any(new < old for new, old in zip(counts, before[1])):
            return [("plain", "sampling…")]
        elapsed = self.previous[0] - before[0]
        read, write = ((new - old) / elapsed / 1e6 for new, old in zip(counts, before[1]))
        self.rates = {"read": read, "write": write}
        return [("read", f"Read {read:.3f} MB/s"), ("write", f"Write {write:.3f} MB/s")]


class Usage(C.Structure):
    # macOS rusage_info_v2, including the intervening accounting fields.
    _fields_ = [
        ("uuid", C.c_uint8 * 16),
        ("user_ticks", C.c_uint64),
        ("system_ticks", C.c_uint64),
        ("accounting", C.c_uint64 * 5),
        ("footprint", C.c_uint64),
        ("started", C.c_uint64),
        ("child_accounting", C.c_uint64 * 7),
        ("bytes_read", C.c_uint64),
        ("bytes_written", C.c_uint64),
    ]


def processes():
    count = libproc.proc_listallpids(None, 0)
    pids = (C.c_int * (max(count, 0) + 1024))()
    count = libproc.proc_listallpids(pids, C.sizeof(pids))
    result = {}
    for pid in pids[:max(count, 0)]:
        usage = Usage()
        if pid <= 0 or libproc.proc_pid_rusage(pid, 2, C.byref(usage)) != 0:
            continue
        result[pid, usage.started] = (
            round((usage.user_ticks + usage.system_ticks) * tick_to_ns), usage.footprint,
            usage.bytes_read, usage.bytes_written,
        )
    return result


def process_name(pid):
    name = C.create_string_buffer(256)
    libproc.proc_name(pid, name, len(name))
    clean = "".join(char for char in name.value.decode(errors="replace") if char.isprintable())
    return clean or "PID"


def process_label(pid, width):
    suffix = f"({pid})"
    return f"{process_name(pid)[:max(1, width - len(suffix))]}{suffix}"


def leaders(rows, unit, width, limit=3):
    labels = []
    for value, pid in heapq.nlargest(limit, rows):
        if value >= 0.05:
            amount = f"{value:.1f}{unit}"
            labels.append(f"{process_label(pid, width - len(amount) - 1)} {amount}")
    return labels


def rankings(current, previous, seconds):
    cpu, memory, reads, writes = [], [], [], {}
    for key, (cpu_ns, footprint, read, written) in current.items():
        pid, _ = key
        memory.append((footprint / 2**20, pid))
        if key in previous:
            old_cpu, _, old_read, old_written = previous[key]
            cpu.append((max(0, cpu_ns - old_cpu) / (seconds * 1e7), pid))
            reads.append(((read - old_read) / (seconds * 1e6), pid))
            if written > old_written:
                writes[key] = written - old_written
    width = max(24, (shutil.get_terminal_size().columns - 18) // 3)
    return (
        leaders(cpu, "%", width, limit=5),
        leaders(memory, "", width),
        leaders(reads, " MB/s", width),
        writes,
        sum(value for value, _ in cpu),
    )


def read_bandwidth(lines, samples, status):
    started = None
    frame = 0
    counts = {}
    for fields in csv.reader(lines):
        fields = [part.strip() for part in fields[:3]]
        if len(fields) < 3:
            continue
        name, inbound, outbound = fields
        if [inbound, outbound] == ["bytes_in", "bytes_out"]:
            now = time.monotonic()
            if frame >= 2:
                samples.put((started, counts))
                status["bandwidth"] = now
            started, counts = now, {}
            frame += 1
            continue
        pid = name.rpartition(".")[2]
        if started is not None and all(n.isdecimal() for n in (pid, inbound, outbound)):
            pid = int(pid)
            counts[pid] = counts.get(pid, 0) + int(inbound) + int(outbound)
    status["bandwidth"] = None


class ResourceBoard:
    seconds = 30

    def __init__(self):
        self.samples = deque()
        self.network = deque()
        self.totals = {}
        self.elapsed = 0.0
        self.records = []

    def accumulate(self, measured, direction):
        for key, values in measured.items():
            combined = self.totals.setdefault(key, [0.0, 0.0, 0.0, 0])
            for index, value in enumerate(values):
                combined[index] += direction * value
            combined[3] += direction
            if not combined[3]:
                del self.totals[key]

    def update(self, now, duration, current, previous, traffic, bandwidth_available, core_count):
        sample = {}
        for key, (cpu, footprint, read, written) in current.items():
            old_cpu, _, old_read, old_written = previous.get(key, current[key])
            sample[key] = (
                max(0, cpu - old_cpu) / 1e9,
                footprint * duration,
                max(0, read - old_read) + max(0, written - old_written),
            )
        self.samples.append((now, duration, sample))
        self.accumulate(sample, 1)
        self.elapsed += duration
        stable = {key[0]: key for key in current if key in previous}
        while True:
            try:
                timestamp, counts = traffic.get_nowait()
            except queue.Empty:
                break
            self.network.append((timestamp, {stable[pid]: count for pid, count in counts.items()
                                             if pid in stable and count}))

        cutoff = now - self.seconds
        while self.samples and self.samples[0][0] <= cutoff:
            _, interval, expired = self.samples.popleft()
            self.accumulate(expired, -1)
            self.elapsed -= interval
        while self.network and self.network[0][0] <= cutoff:
            self.network.popleft()

        end, interval, oldest = self.samples[0]
        excluded = max(0, cutoff - (end - interval))
        elapsed = self.elapsed - excluded
        fraction = excluded / interval
        totals = {
            key: [max(0, value - old * fraction) for value, old in
                  zip(values, oldest.get(key, (0, 0, 0)))] + [0]
            for key, values in self.totals.items()
        }
        if bandwidth_available:
            for _, measured in self.network:
                for key, count in measured.items():
                    totals.setdefault(key, [0, 0, 0, 0])[3] += count

        category_totals = [sum(values) for values in zip(*totals.values())]
        active = [i for i, amount in enumerate(category_totals) if amount > 0]
        ranked = [
            (100 * sum(totals[key][i] / category_totals[i] for i in active) / len(active), key)
            for key in current
        ] if active else []
        rows = []
        self.records = []
        for rank, (score, key) in enumerate(heapq.nlargest(5, ranked), 1):
            cpu, ram, disk, network = totals[key]
            net_rate = f"{network * 8 / elapsed / 1e6:8.2f}" if bandwidth_available else f"{'—':>8}"
            cpu_rate = f"{cpu * 100 / elapsed / core_count:6.1f}" if core_count else f"{'—':>6}"
            rows.append(
                f"{rank}  {process_label(key[0], 23):<23} {score:5.1f} "
                f"{cpu_rate} {ram / elapsed / 2**20:8.0f} {disk / elapsed / 1e6:9.2f} {net_rate}"
            )
            self.records.append({
                "pid": key[0], "name": process_name(key[0]), "score": score,
                "cpu": cpu * 100 / elapsed / core_count if core_count else None,
                "memory": ram / elapsed / 2**20, "disk": disk / elapsed / 1e6,
                "network": network * 8 / elapsed / 1e6 if bandwidth_available else None,
            })
        return rows


class WriterBoard:
    def __init__(self):
        self.samples = deque()
        self.names = {}
        self.positions = {}
        self.records = []

    def update(self, now, seconds, writes):
        for key in writes.keys() - self.names.keys():
            self.names[key] = process_label(key[0], 27)
        self.samples.append((now, writes))
        while self.samples and self.samples[0][0] <= now - 5:
            self.samples.popleft()
        recent = defaultdict(int)
        for _, sample in self.samples:
            for key, count in sample.items():
                recent[key] += count
        self.names = {key: self.names[key] for key in recent}
        leaders = heapq.nlargest(5, recent, key=recent.get)
        rows = []
        self.records = []
        for rank, key in enumerate(leaders, 1):
            old_rank = self.positions.get(key, rank)
            move = "↑" if rank < old_rank else "↓" if rank > old_rank else " "
            rows.append(
                f"{rank}{move} {self.names[key]:<27} "
                f"{writes.get(key, 0) / seconds / 1e6:10.3f} {recent[key] / 1e6:10.3f}"
            )
            self.records.append({
                "pid": key[0], "name": process_name(key[0]),
                "rank": rank, "movement": move.strip(),
                "rate": writes.get(key, 0) / seconds / 1e6,
                "recent": recent[key] / 1e6,
            })
        self.positions = {key: rank for rank, key in enumerate(leaders, 1)}
        return rows


def core_ticks():
    count, size = C.c_uint(), C.c_uint()
    ticks = C.POINTER(C.c_uint)()
    if mach.host_processor_info(host_port, 2, C.byref(count), C.byref(ticks), C.byref(size)):
        return ()
    try:
        return tuple(tuple(ticks[i:i + 4]) for i in range(0, count.value * 4, 4))
    finally:
        mach.vm_deallocate(task_port, ticks, size.value * C.sizeof(C.c_uint))


def cpu_load(current, previous):
    if not current or len(current) != len(previous):
        return None, []
    totals, busy = [], []
    for newer, older in zip(current, previous):
        deltas = [(new - old) % 2**32 for new, old in zip(newer, older)]
        total = sum(deltas)
        totals.append(total)
        busy.append(total - deltas[2])  # USER, SYSTEM, IDLE, NICE
    overall = 100 * sum(busy) / sum(totals) if sum(totals) else 0
    return overall, [round(100 * b / t) if t else 0 for b, t in zip(busy, totals)]


def command_output(*args):
    return subprocess.run(
        args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        text=True, errors="replace", env=locale,
    ).stdout


def default_interface():
    for family in ("-inet", "-inet6"):
        output = command_output("/sbin/route", "-n", "get", family, "default")
        match = re.search(r"^\s*interface:\s+(\S+)", output, re.MULTILINE)
        if match:
            return match[1]
    return None


libc = mach
libc.sysctl.argtypes = [C.POINTER(C.c_int), C.c_uint, C.c_void_p, C.POINTER(C.c_size_t), C.c_void_p, C.c_size_t]
libc.if_nametoindex.argtypes = [C.c_char_p]
libc.if_nametoindex.restype = C.c_uint
IFLIST2 = (C.c_int * 6)(4, 17, 0, 0, 6, 0)  # CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0
COUNTER_WRAP = 2**32  # the routing socket reports byte counters modulo 2^32


def native_interface_counters(interface):
    """Bytes in and out from the kernel's interface list, with no process launch."""
    index = libc.if_nametoindex(interface.encode())
    if not index:
        return None
    size = C.c_size_t(0)
    if libc.sysctl(IFLIST2, 6, None, C.byref(size), None, 0) != 0 or not size.value:
        return None
    size.value += 4096  # interfaces can appear between the two calls
    buffer = C.create_string_buffer(size.value)
    if libc.sysctl(IFLIST2, 6, buffer, C.byref(size), None, 0) != 0:
        return None
    raw = memoryview(buffer.raw)[:size.value]
    offset = 0
    while offset + 112 <= len(raw):
        length, _, kind = struct.unpack_from("HBB", raw, offset)
        if length == 0:
            break
        # RTM_IFINFO2 (0x12): if_msghdr2, whose if_data64 starts at byte 32.
        if kind == 0x12 and struct.unpack_from("H", raw, offset + 12)[0] == index:
            received, sent = struct.unpack_from("QQ", raw, offset + 96)
            return received, sent
        offset += length
    return None


def interface_sample(interface):
    if not interface:
        return None
    try:
        counters = native_interface_counters(interface)
    except (OSError, struct.error, UnicodeError):
        counters = None
    if counters:
        return (time.monotonic(), interface) + counters
    for line in command_output("/usr/sbin/netstat", "-I", interface, "-b", "-n").splitlines():
        fields = line.split()
        if (len(fields) >= 10 and fields[0].rstrip("*") == interface
                and fields[2].startswith("<Link#")
                and fields[-5].isdigit() and fields[-2].isdigit()):
            return time.monotonic(), interface, int(fields[-5]), int(fields[-2])
    return None


def counter_rates(current, previous):
    """Mbps down and up between two samples, or None when they cannot be compared."""
    if not current or not previous or current[1] != previous[1]:
        return None
    elapsed = current[0] - previous[0]
    if elapsed <= 0:
        return None
    return tuple((current[i] - previous[i]) % COUNTER_WRAP * 8e-6 / elapsed for i in (2, 3))


def network_parts(interface, current, previous):
    if not interface:
        return [("plain", "Default route unavailable")]
    if not current:
        return [("plain", f"{interface} · counters unavailable")]
    rates = counter_rates(current, previous)
    if rates is None:
        return [("plain", f"{interface} · sampling…")]
    down, up = rates
    return [
        ("plain", interface),
        ("download", f"↓ {down:.3f} Mbps ({down / 1000:.6f} Gbps)"),
        ("upload", f"↑ {up:.3f} Mbps ({up / 1000:.6f} Gbps)"),
    ]


def metric_styles():
    styles = {"plain": curses.A_NORMAL, "label": curses.A_BOLD, "hint": curses.A_DIM}
    colors = {
        "download": (curses.COLOR_GREEN, 77),
        "upload": (curses.COLOR_RED, 203),
        "read": (curses.COLOR_CYAN, 45),
        "write": (curses.COLOR_YELLOW, 220),
        "cpu_process": (curses.COLOR_MAGENTA, 177),
        "ram_process": (curses.COLOR_CYAN, 111),
        "reader": (curses.COLOR_MAGENTA, 80),
        "writer": (curses.COLOR_GREEN, 215),
        "resources": (curses.COLOR_MAGENTA, 183),
    }
    styles.update(dict.fromkeys(colors, curses.A_BOLD))
    if curses.has_colors():
        try:
            curses.use_default_colors()
        except curses.error:
            return styles
        for pair, (label, (basic, extended)) in enumerate(colors.items(), 1):
            if pair < curses.COLOR_PAIRS:
                curses.init_pair(pair, extended if curses.COLORS >= 256 else basic, -1)
                styles[label] |= curses.color_pair(pair)
    return styles


def draw_metrics(screen, metrics, styles, footer):
    height, width = screen.getmaxyx()
    limit = max(1, width - 1)
    screen.erase()
    row = 0
    footer_start = max(0, height - len(footer))
    for index, (label, parts) in enumerate(metrics + footer):
        if index == len(metrics):
            row = footer_start
        if index < len(metrics) and row >= footer_start:
            continue
        boundary = footer_start if index < len(metrics) else height
        column = 0
        if row >= boundary:
            break
        if label:
            screen.addnstr(row, 0, label, limit, styles["label"])
            column = min(11, limit)
        for style, value in parts:
            if column + len(value) > limit and column > (11 if label else 0):
                row += 1
                column = 11 if label and limit > 22 else 0
            if row >= boundary:
                break
            screen.addnstr(row, column, value, max(0, limit - column), styles[style])
            column += len(value) + 2
        row += 1
    screen.refresh()


def process_parts(items, style, fallback):
    return [(style, item) for item in items] or [("plain", fallback)]


def core_table(usage, width):
    if not usage:
        return [("Cores", [("plain", "unavailable")])]
    rows = []
    columns = max(1, (width - 12) // 5)
    for start in range(0, len(usage), columns):
        values = usage[start:start + columns]
        rows.append(("Core", [("hint", "".join(f"{i:>5}" for i in range(start, start + len(values))))]))
        rows.append(("Busy", [("plain", "".join(f"{str(value) + '%':>5}" for value in values))]))
    return rows


class PingMonitor:
    def __init__(self, target, interval=1):
        self.target = target
        self.results = deque(maxlen=4)
        self.lock = threading.Lock()
        self.stopping = threading.Event()
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.interval = interval

    def probe(self):
        try:
            with subprocess.Popen(
                ["/sbin/ping", "-n", "-c", "1", "-W", "1000", "-t", "2", self.target],
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                text=True, errors="replace", env=locale,
            ) as child:
                try:
                    child.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
                    return "upload", "lost"
                output = child.stdout.read()
                returncode = child.returncode
        except OSError:
            return "upload", "error"
        reply = re.search(r"time([=<])([\d.]+)\s*ms", output)
        if returncode == 0 and reply:
            milliseconds = float(reply[2])
            latency = f"{milliseconds:.0f}ms" if milliseconds < 1000 else f"{milliseconds / 1000:.1f}s"
            return "download", latency
        if "cannot resolve" in output.lower() or "unknown host" in output.lower():
            return "upload", "DNS!"
        if returncode == 2 or "100.0% packet loss" in output:
            return "upload", "lost"
        return "upload", "error"

    def run(self):
        while not self.stopping.is_set():
            started = time.monotonic()
            style, outcome = self.probe()
            with self.lock:
                self.results.append((style, f"{time.strftime('%H:%M:%S')} {outcome}"))
            self.stopping.wait(max(0, started + self.interval - time.monotonic()))

    def parts(self):
        with self.lock:
            recent = list(self.results)
        return [("hint", "waiting…")] * (4 - len(recent)) + recent


class StreamingPing(PingMonitor):
    """One long-running ping instead of a new process for every probe. Used by the app, where
    launching a ping every few seconds cost more than the probe itself."""

    REPLY = re.compile(r"time[=<]([\d.]+)\s*ms")

    def __init__(self, target, interval=3):
        super().__init__(target, interval)
        self.child = None
        self.last_line = None

    def record(self, style, outcome):
        with self.lock:
            self.results.append((style, f"{time.strftime('%H:%M:%S')} {outcome}"))
            self.last_line = time.monotonic()

    def watchdog(self):
        # A ping that goes quiet (no reply and no timeout line) counts as lost.
        while not self.stopping.wait(self.interval):
            with self.lock:
                quiet = self.last_line is not None and time.monotonic() - self.last_line > self.interval * 3 + 2
            if quiet:
                self.record("upload", "lost")

    def run(self):
        threading.Thread(target=self.watchdog, daemon=True).start()
        while not self.stopping.is_set():
            try:
                self.child = subprocess.Popen(
                    ["/sbin/ping", "-n", "-i", str(self.interval), "-W", "2000", self.target],
                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                    text=True, errors="replace", env=locale,
                )
            except OSError:
                self.record("upload", "error")
                self.stopping.wait(10)
                continue
            with self.lock:
                self.last_line = time.monotonic()
            for line in self.child.stdout:
                reply = self.REPLY.search(line)
                if reply:
                    milliseconds = float(reply[1])
                    latency = f"{milliseconds:.0f}ms" if milliseconds < 1000 else f"{milliseconds / 1000:.1f}s"
                    self.record("download", latency)
                elif line.startswith("Request timeout") or "No route to host" in line or "is down" in line:
                    self.record("upload", "lost")
            self.child.wait()
            if not self.stopping.is_set():
                # ping exits when the network disappears; try again shortly.
                self.record("upload", "lost")
                self.stopping.wait(self.interval)

    def stop(self):
        self.stopping.set()
        child = self.child
        if child is not None and child.poll() is None:
            child.terminate()


def ping_rows(pings, width):
    column_width = max(1, (width - 3) // 2)
    columns = [
        [("label", f"Ping {ping.target}"), *ping.parts()]
        for ping in pings
    ]
    return [
        ("", [(style, text[:column_width].ljust(column_width)) for style, text in pair])
        for pair in zip(*columns)
    ]


def dashboard(screen, interface_override, status, traffic, disk, pings):
    curses.curs_set(0)
    screen.timeout(1000)
    styles = metric_styles()
    previous = processes()
    previous_cores = core_ticks()
    interface = interface_override or default_interface()
    previous_network = interface_sample(interface)
    disk.sample()
    last_route_check = time.monotonic()
    last = time.monotonic()
    writers = WriterBoard()
    resources = ResourceBoard()

    while screen.getch() not in (ord("q"), ord("Q")):
        current = processes()
        now = time.monotonic()
        seconds = now - last
        cpu, ram, readers, writes, process_cpu = rankings(current, previous, seconds)
        writer_rows = writers.update(now, seconds, writes)
        cores = core_ticks()
        overall, core_usage = cpu_load(cores, previous_cores)
        bandwidth_time = status["bandwidth"]
        bandwidth_available = bandwidth_time is not None and now - bandwidth_time < 4
        resource_rows = resources.update(
            now, seconds, current, previous, traffic, bandwidth_available, len(cores)
        )
        previous, last = current, now
        previous_cores = cores
        if not interface_override and now - last_route_check >= 5:
            interface = default_interface()
            last_route_check = now
        network = interface_sample(interface)
        quiet = "no measurable activity" if current else "counters unavailable"
        _, width = screen.getmaxyx()
        overall_text = f"{overall:.1f}% busy" if overall is not None else "unavailable"
        if core_usage and current:
            overall_text += f"  ·  {process_cpu / len(core_usage):.1f}% from sampled processes"
        metrics = [
            ("Network", network_parts(interface, network, previous_network)),
            ("Disk", disk.sample()),
            ("Readers", process_parts(readers, "reader", quiet)),
            ("RAM", [("plain", memory_used())]),
            ("RAM MiB", process_parts(ram, "ram_process", "counters unavailable")),
            ("CPU", [("plain", overall_text)]),
            ("CPU top", process_parts(cpu, "cpu_process", quiet)),
            *core_table(core_usage, width),
            ("Writers", [("hint", f"{'#  Process (PID)':<31} {'Now MB/s':>10} {'Last 5s MB':>10}")]),
            *[("", [("writer", " " * 11 + row)]) for row in writer_rows],
        ]
        if not writer_rows:
            metrics.append(("", [("hint", quiet)]))
        footer = [
            ("Top 5", [("label", "30s resource average"),
                       ("hint", "· q to quit" if bandwidth_available else "· process bandwidth unavailable · q to quit")]),
            ("", [("hint", f"{'#  Process (PID)':<26} {'Score':>5} {'CPU%':>6} {'RAM MiB':>8} {'Disk MB/s':>9} {'Net Mb/s':>8}")]),
            *[("", [("resources", row)]) for row in resource_rows],
            *ping_rows(pings, width),
        ]
        previous_network = network
        draw_metrics(screen, metrics, styles, footer)


# ---------------------------------------------------------------------------
# Live JSON mode for the Mac app: triage view of what is slowing the Mac down.
# ---------------------------------------------------------------------------

mach.sysctlbyname.argtypes = [C.c_char_p, C.c_void_p, C.POINTER(C.c_size_t), C.c_void_p, C.c_size_t]
mach.sysctlbyname.restype = C.c_int
libproc.proc_pidpath.argtypes = [C.c_int, C.c_void_p, C.c_uint32]


def sysctl_value(name, ctype):
    value = ctype()
    size = C.c_size_t(C.sizeof(value))
    return value.value if mach.sysctlbyname(name, C.byref(value), C.byref(size), None, 0) == 0 else None


class TimeValue(C.Structure):
    _fields_ = [("sec", C.c_long), ("usec", C.c_int)]


def boot_time():
    """Epoch seconds of the last full boot (kern.boottime), or None."""
    value = TimeValue()
    size = C.c_size_t(C.sizeof(value))
    if mach.sysctlbyname(b"kern.boottime", C.byref(value), C.byref(size), None, 0):
        return None
    return float(value.sec)


_start_cache = {}


def raw_process_start(pid):
    text = command_output("/bin/ps", "-o", "lstart=", "-p", str(pid)).strip()
    if not text:
        return None
    try:
        return time.mktime(time.strptime(" ".join(text.split()), "%a %b %d %H:%M:%S %Y"))
    except ValueError:
        return None


def process_start(pid):
    """Wall-clock start (epoch seconds) of a process, cached per pid. Counts time asleep too.

    Processes launched at boot, before the clock was set (launchd, WindowServer), report a start
    time in 1970. For those, use the boot time plus their offset from launchd."""
    if pid in _start_cache:
        return _start_cache[pid]
    started = raw_process_start(pid)
    if started is not None and started < 1e9:
        booted, init = boot_time(), raw_process_start(1)
        started = booted + max(0.0, started - init) if booted and init is not None and init < 1e9 else None
    if len(_start_cache) > 64:
        _start_cache.clear()
    _start_cache[pid] = started
    return started


class SwapUsage(C.Structure):
    _fields_ = [("total", C.c_uint64), ("avail", C.c_uint64), ("used", C.c_uint64),
                ("pagesize", C.c_uint32), ("encrypted", C.c_int32)]


def swap_usage():
    usage = SwapUsage()
    size = C.c_size_t(C.sizeof(usage))
    if mach.sysctlbyname(b"vm.swapusage", C.byref(usage), C.byref(size), None, 0):
        return 0.0, 0.0
    return usage.total / 2**20, usage.used / 2**20


def memory_counters():
    stats = VMStatistics()
    count = C.c_uint(C.sizeof(stats) // C.sizeof(C.c_int))
    if mach.host_statistics64(host_port, 4, C.byref(stats), C.byref(count)):
        return None
    page = os.sysconf("SC_PAGE_SIZE")
    mib = page / 2**20
    return {
        "app": max(0, stats.internal - stats.purgeable) * mib,
        "wired": stats.wired * mib,
        "compressed": stats.compressed * mib,
        "cached": (stats.external + stats.purgeable) * mib,
        "swapPages": stats.compression_events[2] + stats.compression_events[3],
        "page": page,
    }


VERSION_NAME = re.compile(r"^[\d.]+$")
FRIENDLY_NAMES = {"com.apple.Virtualization.VirtualMachine": "Virtual Machine host"}


def classify(path):
    """Group helper processes under the app that owns them (Slack Helper -> Slack)."""
    if not path:
        return None
    match = re.search(r"/([^/]+)\.app(?:/|$)", path)
    if match:
        return match[1]
    parts = path.split("/")
    base = parts[-1]
    if VERSION_NAME.match(base) and len(parts) >= 3:
        base = parts[-3]
    return FRIENDLY_NAMES.get(base, base)


mach.mach_absolute_time.restype = C.c_uint64
try:
    _responsible = C.CDLL("/usr/lib/system/libquarantine.dylib").responsibility_get_pid_responsible_for_pid
    _responsible.argtypes = [C.c_int]
    _responsible.restype = C.c_int
except (OSError, AttributeError):
    _responsible = None


def responsible_pid(pid):
    """The app macOS holds responsible for a helper process (what Activity Monitor and privacy prompts use)."""
    return _responsible(pid) if _responsible else -1


class Resolver:
    def __init__(self):
        self.names, self.paths, self.labels, self.owners = {}, {}, {}, {}
        self.buffer = C.create_string_buffer(4096)

    def path(self, pid):
        if pid not in self.paths:
            length = libproc.proc_pidpath(pid, self.buffer, len(self.buffer))
            self.paths[pid] = self.buffer.value.decode(errors="replace") if length > 0 else ""
        return self.paths[pid]

    def name(self, pid):
        hit = self.names.get(pid)
        if hit is None:
            hit = classify(self.path(pid)) or process_name(pid)
            if hit != "PID":
                self.names[pid] = hit
        return hit

    def label(self, pid):
        hit = self.labels.get(pid)
        if hit is None:
            hit = process_name(pid)
            if hit != "PID":
                self.labels[pid] = hit
        return hit

    def owner(self, pid):
        if pid not in self.owners:
            owner_pid = responsible_pid(pid)
            name = self.name(owner_pid) if owner_pid and owner_pid > 0 and owner_pid != pid else None
            self.owners[pid] = (name if name != "PID" else None, owner_pid if name else None)
        return self.owners[pid]

    def prune(self, alive):
        for cache in (self.names, self.paths, self.labels, self.owners):
            for pid in cache.keys() - alive:
                del cache[pid]


class TopWatcher:
    """Streams `top` so the app can also see system owned processes (WindowServer,
    security agents) and each process's compressed memory, which libproc hides."""

    LINE = re.compile(r"^\s*(\d+)\s+(.+?)\s+(\d+(?:\.\d+)?)\s+(\d+[BKMG]?)[+-]?\s+(\d+[BKMG]?)[+-]?\s+([a-z]+)\s*$")
    UNITS = {"B": 1 / 2**20, "K": 1 / 1024, "M": 1.0, "G": 1024.0}

    def __init__(self, interval=10):
        self.interval = interval
        self.lock = threading.Lock()
        self.data = {}
        self.stamp = None
        self.cpu_valid = False
        self.child = None
        self.stopping = threading.Event()
        self.restart = threading.Event()
        self.thread = threading.Thread(target=self.run, daemon=True)

    @staticmethod
    def mib(text):
        unit = text[-1] if text[-1] in "BKMG" else "B"
        number = text[:-1] if text[-1] in "BKMG" else text
        return float(number) * TopWatcher.UNITS[unit]

    def set_interval(self, seconds):
        # top is the costliest part of the collector. It only supplies compressed memory and the
        # processes libproc cannot see, which change slowly, so it runs no more than every 10 s.
        wanted = max(10, min(30, int(seconds * 2 + 0.999)))
        if wanted != self.interval:
            self.interval = wanted
            self.restart.set()
            if self.child is not None and self.child.poll() is None:
                self.child.terminate()

    def publish(self, frame, cpu_valid):
        """Each top run reports 0% CPU for everything in its first frame. A first frame is
        used only when nothing better is held; otherwise the last good frame stays until the
        new run produces its second."""
        with self.lock:
            if not cpu_valid and self.cpu_valid:
                return
            self.data = frame
            self.cpu_valid = cpu_valid
            self.stamp = time.monotonic()

    def run(self):
        # top hands over a frame only when the next one starts, a full interval later. One quick
        # single frame first puts system processes on screen at once instead of after 10 s.
        quick = True
        while not self.stopping.is_set():
            self.restart.clear()
            try:
                self.child = subprocess.Popen(
                    ["/usr/bin/top", "-l", "1" if quick else "0", "-s", str(self.interval), "-stats",
                     "pid,command,cpu,mem,cmprs,state"],
                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                    text=True, errors="replace", env=locale,
                )
            except OSError:
                return
            frame, frames = {}, 0
            for line in self.child.stdout:
                if line.startswith("Processes:"):
                    if frame:
                        frames += 1
                        self.publish(frame, frames >= 2)
                    frame = {}
                    continue
                match = self.LINE.match(line)
                if match:
                    frame[int(match[1])] = (
                        match[2].strip(), float(match[3]), self.mib(match[4]),
                        self.mib(match[5]), match[6],
                    )
            if frame and not self.restart.is_set():
                frames += 1
                self.publish(frame, frames >= 2)
            if quick:
                quick = False
                continue
            if not self.restart.is_set():
                self.stopping.wait(2)

    def start(self):
        self.thread.start()

    def stop(self):
        self.stopping.set()
        if self.child is not None and self.child.poll() is None:
            self.child.terminate()
            try:
                self.child.wait(timeout=2)
            except subprocess.TimeoutExpired:
                self.child.kill()

    def snapshot(self):
        with self.lock:
            age = None if self.stamp is None else time.monotonic() - self.stamp
            return self.data, age, self.cpu_valid


def clamp_interval(value):
    return min(60.0, max(0.25, float(value)))


def read_settings(settings, wake, watcher=None):
    # The Mac app sends lines such as "interval 2" when the refresh control changes.
    try:
        for line in sys.stdin:
            fields = line.split()
            if len(fields) == 2 and fields[0] == "interval":
                try:
                    settings["interval"] = clamp_interval(fields[1])
                except ValueError:
                    continue
                if watcher is not None:
                    watcher.set_interval(settings["interval"])
                wake.set()
    except (OSError, ValueError):
        pass


def human(mib):
    return f"{mib / 1024:.1f} GB" if mib >= 1024 else f"{mib:.0f} MB"


def ping_millis(ping):
    results = ping.parts()
    if not results:
        return None, None
    style, text = results[-1]
    if style == "hint":
        return None, None
    outcome = text.split(" ", 1)[-1]
    match = re.fullmatch(r"([\d.]+)(ms|s)", outcome)
    if style == "download" and match:
        return True, float(match[1]) * (1000 if match[2] == "s" else 1)
    return False, None


SEVERITY = {"ok": 0, "warning": 1, "critical": 2}


def member_name(group_name, label):
    return f"{group_name} {label}" if VERSION_NAME.match(label) else label


def culprit(group):
    if group.get("owner"):
        note = f" (part of {group['owner']})"
    elif group["count"] > 1:
        note = f" ({group['count']} processes)"
    else:
        note = ""
    return f"{group['name']}{note} {human(group['total'])}"


def diagnose(system, levels, memory_groups, cpu_groups, disk_groups, pings, windowserver, fixes):
    order = ["memory", "cpu", "disk", "network"]
    worst = max(order, key=lambda item: (SEVERITY[levels[item]], -order.index(item)))
    others = [f"{item} ({levels[item]})" for item in order if item != worst and levels[item] != "ok"]
    if levels[worst] == "ok":
        return {"level": "ok", "title": "Everything looks healthy.",
                "detail": f"Memory {human(system['used'])} of {human(system['memTotal'])} in use, "
                          f"CPU {system['cpu'] or 0:.0f}% busy. Nothing is slowing the Mac down right now."}
    if worst == "memory":
        title = ("Memory is exhausted. This is what makes the Mac freeze."
                 if levels[worst] == "critical" else "Memory is under pressure.")
        killable = [g for g in memory_groups if not g["hidden"]]
        detail = (f"{human(system['used'])} of {human(system['memTotal'])} in use and {human(system['swapUsed'])} "
                  f"pushed out to swap ({system['swapRate']:.0f} MB/s of swapping right now). "
                  "Biggest: " + "; ".join(culprit(g) for g in killable[:3]) + ".")
        if fixes:
            detail += " Quickest relief: " + ", then ".join(
                f"quit {f['name']} (frees {human(f['frees'])})" for f in fixes[:2]) + "."
    elif worst == "cpu":
        title = "The CPU is overloaded." if levels[worst] == "critical" else "The CPU is busy."
        detail = (f"{system['cpu'] or 0:.0f}% busy, load average {system['load1']:.0f} on {system['cores']} cores. "
                  "Heaviest: " + "; ".join(
                      f"{g['name']}{' (part of ' + g['owner'] + ')' if g.get('owner') else ''} {g['cpu']:.0f}%"
                      for g in cpu_groups[:3]) + ".")
    elif worst == "disk":
        title = "The disk is saturated."
        detail = "Heaviest disk activity: " + "; ".join(f"{g['name']} {g['io']:.0f} MB/s" for g in disk_groups[:3]) + "."
    else:
        title = "The network is struggling."
        detail = "Pings are slow or being lost. This is the connection or Wi-Fi, not apps on the Mac."
    if windowserver and (windowserver["cpu"] >= 60 or windowserver["total"] >= 3000):
        detail += (f" Screen drawing (WindowServer) is at {windowserver['cpu']:.0f}% CPU and "
                   f"{human(windowserver['total'])}: that is what stalls clicks. Use the Reset button below.")
    if others:
        detail += " Also watch: " + ", ".join(others) + "."
    return {"level": levels[worst], "title": title, "detail": detail}


def stream_dashboard(interface_override, disk, pings, watcher, interval=1.0):
    settings = {"interval": clamp_interval(interval)}
    wake = threading.Event()
    threading.Thread(target=read_settings, args=(settings, wake, watcher), daemon=True).start()
    watcher.set_interval(settings["interval"])
    resolver = Resolver()
    previous = processes()
    previous_cores = core_ticks()
    interface = interface_override or default_interface()
    previous_network = interface_sample(interface)
    down = up = None
    counters_before = memory_counters()
    total_mib = (sysctl_value(b"hw.memsize", C.c_uint64) or 0) / 2**20
    efficiency_cores = sysctl_value(b"hw.perflevel1.logicalcpu", C.c_int) or 0
    disk.sample()
    last_route_check = last_network = last = time.monotonic()
    last_tracked = float("-inf")

    while True:
        wake.wait(max(0, last + settings["interval"] - time.monotonic()))
        wake.clear()
        if time.monotonic() - last < 0.2:
            continue
        current = processes()
        now = time.monotonic()
        duration = now - last
        cores = core_ticks()
        cpu, per_core = cpu_load(cores, previous_cores)

        # The default route rarely changes, so look it up every 30 seconds, or at once when the
        # current interface stops answering.
        if not interface_override and (now - last_route_check >= 30 or previous_network is None):
            if now - last_route_check >= 4:
                interface = default_interface()
                last_route_check = now
        if now - last_network >= 2:
            network = interface_sample(interface)
            rates = counter_rates(network, previous_network)
            if rates is not None:
                down, up = rates
            previous_network, last_network = network, now
        disk.sample()

        top_data, top_age, top_cpu_valid = watcher.snapshot()
        top_fresh = top_age is not None and top_age < watcher.interval * 3 + 2
        if not top_fresh:
            top_data = {}
        top_pid = watcher.child.pid if watcher.child is not None else -1
        resolver.prune({key[0] for key in current} | set(top_data))

        groups, members, starts = {}, {}, {}
        now_ticks = mach.mach_absolute_time()

        def uptime(pid):
            started = starts.get(pid)
            return round((now_ticks - started) * tick_to_ns / 1e9) if started else None

        def group_for(pid):
            name = resolver.name(pid)
            if name == "PID":  # exited before it could be named
                return None
            record = groups.get(name)
            if record is None:
                record = groups[name] = {
                    "name": name, "count": 0, "pids": [], "main": pid, "mainRam": -1.0,
                    "ram": 0.0, "cmprs": 0.0, "cpu": 0.0, "read": 0.0, "write": 0.0, "hidden": True,
                }
                members[name] = []
            return record

        visible = set()
        for key, (cpu_ns, footprint, read, written) in current.items():
            pid = key[0]
            visible.add(pid)
            starts[pid] = key[1]
            record = group_for(pid)
            if record is None:
                continue
            ram = footprint / 2**20
            compressed = top_data.get(pid, ("", 0, 0, 0.0, ""))[3]
            process_cpu = 0.0
            record["count"] += 1
            record["pids"].append(pid)
            record["ram"] += ram
            record["cmprs"] += compressed
            record["hidden"] = False
            if ram > record["mainRam"]:
                record["main"], record["mainRam"] = pid, ram
            if key in previous:
                old_cpu, _, old_read, old_written = previous[key]
                process_cpu = max(0, cpu_ns - old_cpu) / duration / 1e7
                record["read"] += max(0, read - old_read) / duration / 1e6
                record["write"] += max(0, written - old_written) / duration / 1e6
            record["cpu"] += process_cpu
            members[record["name"]].append((pid, ram, compressed, process_cpu))
        for pid, (_, top_cpu, mem, cmprs, _) in top_data.items():
            if pid in visible or pid == top_pid:
                continue
            record = group_for(pid)
            if record is None:
                continue
            record["count"] += 1
            record["pids"].append(pid)
            record["ram"] += mem
            record["cmprs"] += cmprs
            process_cpu = top_cpu if top_cpu_valid else 0.0
            record["cpu"] += process_cpu
            if mem > record["mainRam"]:
                record["main"], record["mainRam"] = pid, mem
            members[record["name"]].append((pid, mem, cmprs, process_cpu))

        everything = list(groups.values())
        for record in everything:
            record["total"] = record["ram"] + record["cmprs"]
            record["io"] = record["read"] + record["write"]
            record["pids"] = record["pids"][:200]

        def export(record):
            """A group plus what the app needs to be specific: owner app, uptime and each process."""
            biggest = heapq.nlargest(8, members.get(record["name"], []), key=lambda m: m[1] + m[2])
            owner_name, owner_pid = resolver.owner(record["main"])
            if owner_name == record["name"]:
                owner_name = None
            owner_group = groups.get(owner_name) if owner_name else None
            exported = {key: (round(value, 2) if isinstance(value, float) else value)
                        for key, value in record.items() if key != "mainRam"}
            exported.update({
                "owner": owner_name,
                "ownerPids": (owner_group["pids"] if owner_group else [owner_pid] if owner_pid else [])[:200],
                "up": uptime(record["main"]),
            })
            # Path and per-process rows go once per group in "details", however many lists the
            # group ranks in. Only groups of several processes get rows.
            detail = {"path": resolver.path(record["main"]) or None}
            if record["count"] > 1:
                detail["members"] = [{"pid": pid, "name": member_name(record["name"], resolver.label(pid)),
                                      "ram": round(ram), "cmprs": round(comp),
                                      "cpu": round(cpu_value, 1), "up": uptime(pid)}
                                     for pid, ram, comp, cpu_value in biggest]
            details[record["name"]] = detail
            return exported

        exported_cache, details = {}, {}

        def export_once(record):
            # A group can rank in several lists; build its export once per sample.
            hit = exported_cache.get(record["name"])
            if hit is None:
                hit = exported_cache[record["name"]] = export(record)
            return hit

        def trimmed(rows, limit, floor, field):
            ranked = [r for r in heapq.nlargest(limit, rows, key=lambda r: r[field]) if r[field] >= floor]
            return [export_once(r) for r in ranked]

        memory_top = trimmed(everything, 10, 1, "total")
        cpu_top = trimmed(everything, 8, 0.5, "cpu")
        disk_top = trimmed(everything, 6, 0.02, "io")

        # The specific things to quit first: the biggest killable apps, or the app that owns them.
        # The app showing this dashboard is never offered: it cannot quit itself from there.
        fixes, seen = [], set()
        dashboard_pid = os.getppid()
        for group in memory_top:
            if group["hidden"]:
                continue
            owner = group.get("owner")
            target = groups.get(owner) if owner in groups and not groups[owner]["hidden"] else groups.get(group["name"])
            if target is None or target["name"] in seen or dashboard_pid in target["pids"]:
                continue
            seen.add(target["name"])
            item = dict(export_once(target))
            owned = target["name"] != group["name"]
            item["frees"] = round(target["total"] + (group["total"] if owned else 0))
            if owned:
                item["reason"] = (f"Quitting {target['name']} also ends {group['name']} "
                                  f"({human(group['total'])}), which it started.")
            fixes.append(item)
            if len(fixes) == 3:
                break

        raw_counters = counters = memory_counters()
        swap_total, swap_used = swap_usage()
        swap_rate = 0.0
        if counters and counters_before:
            swap_rate = max(0, counters["swapPages"] - counters_before["swapPages"]) \
                * counters["page"] / 2**20 / duration
        counters = counters or {"app": 0, "wired": 0, "compressed": 0, "cached": 0, "swapPages": 0, "page": 16384}
        used = counters["app"] + counters["wired"] + counters["compressed"]
        pressure = sysctl_value(b"kern.memorystatus_vm_pressure_level", C.c_int) or 1
        free_percent = sysctl_value(b"kern.memorystatus_level", C.c_int)
        load1, load5, load15 = os.getloadavg()
        core_count = len(cores) or os.cpu_count() or 1

        swap_ratio = swap_used / total_mib if total_mib else 0
        memory_level = ("critical" if pressure >= 4 or swap_ratio >= 0.5 or swap_rate >= 20 else
                        "warning" if pressure >= 2 or swap_ratio >= 0.15 or swap_rate >= 3
                        or (free_percent is not None and free_percent <= 10) else "ok")
        load_per_core = load1 / core_count
        cpu_level = ("critical" if (cpu or 0) >= 90 or load_per_core >= 10 else
                     "warning" if (cpu or 0) >= 60 or load_per_core >= 3 else "ok")
        io_rate = (disk.rates["read"] + disk.rates["write"]) if disk.rates else 0
        disk_level = "critical" if io_rate >= 1000 else "warning" if io_rate >= 300 else "ok"
        ping_states = [ping_millis(ping) for ping in pings]
        known = [state for state in ping_states if state[0] is not None]
        network_level = "ok"
        if known:
            if all(ok is False for ok, _ in known):
                network_level = "critical"
            elif any(ok is False or (ms or 0) >= 250 for ok, ms in known):
                network_level = "warning"
        levels = {"memory": memory_level, "cpu": cpu_level, "disk": disk_level, "network": network_level}

        system = {
            "memTotal": round(total_mib), "used": round(used), "app": round(counters["app"]),
            "wired": round(counters["wired"]), "compressed": round(counters["compressed"]),
            "cached": round(counters["cached"]), "freePct": free_percent, "pressure": pressure,
            "swapUsed": round(swap_used), "swapTotal": round(swap_total), "swapRate": round(swap_rate, 1),
            "load1": round(load1, 2), "load5": round(load5, 2), "load15": round(load15, 2),
            "cpu": None if cpu is None else round(cpu, 1), "cores": core_count,
            "perCore": per_core, "efficiencyCores": efficiency_cores,
        }
        windowserver = next((r for r in everything if r["name"] == "WindowServer"), None)
        # Per-app memory for the history database: every visible app above a small floor.
        # It is written once a minute, so it is sent once a minute rather than with every sample.
        tracked = None
        if now - last_tracked >= 60:
            last_tracked = now
            tracked = [{"name": r["name"], "total": round(r["total"]), "main": r["main"],
                        "pids": ([r["main"]] + [pid for pid in r["pids"] if pid != r["main"]])[:8]}
                       for r in heapq.nlargest(60, everything, key=lambda r: r["total"])
                       if r["total"] >= 40]
        snapshot = {
            "system": system, "levels": levels,
            "verdict": diagnose(system, levels, memory_top, cpu_top, disk_top, pings, windowserver, fixes),
            "fixes": fixes, "details": details,
            "memTop": memory_top[:8], "cpuTop": cpu_top, "diskTop": disk_top,
            "interface": interface or "No default route", "down": down, "up": up,
            "disk": disk.rates, "topAvailable": top_fresh,
            "boot": boot_time(),
            "windowServerStart": process_start(windowserver["main"]) if windowserver else None,
            "pings": [{"target": ping.target, "ok": state[0], "ms": state[1]}
                      for ping, state in zip(pings, ping_states)],
        }
        if tracked is not None:
            snapshot["tracked"] = tracked
        print(json.dumps(snapshot, allow_nan=False, separators=(",", ":")), flush=True)
        previous, previous_cores, counters_before, last = current, cores, raw_counters or counters_before, now


def monitor(interface_override, json_mode=False, interval=1.0):
    status = {"bandwidth": None}
    traffic = queue.SimpleQueue()
    disk = DiskSampler()
    command = ["/usr/bin/nettop", "-n", "-P", "-d", "-x", "-L", "0", "-s", "1",
               "-t", "external", "-J", "bytes_in,bytes_out"]
    child = None
    watcher = TopWatcher() if json_mode else None
    if json_mode:
        # The app keeps one ping running to 8.8.8.8 and checks google.com, which also tests DNS,
        # every 15 seconds: 4 process launches a minute instead of 40.
        pings = [StreamingPing("8.8.8.8", 3), PingMonitor("google.com", 15)]
    else:
        pings = [PingMonitor(target, 1) for target in ("8.8.8.8", "google.com")]
    try:
        for ping in pings:
            ping.thread.start()
        if not json_mode:
            # Per process network needs nettop, which can use a full CPU core, so the app skips it.
            try:
                child = subprocess.Popen(
                    command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                    text=True, errors="replace", env=locale,
                )
            except OSError:
                pass
            if child is not None:
                threading.Thread(target=read_bandwidth, args=(child.stdout, traffic, status), daemon=True).start()
        if json_mode:
            watcher.start()
            stream_dashboard(interface_override, disk, pings, watcher, interval)
        else:
            curses.wrapper(dashboard, interface_override, status, traffic, disk, pings)
    finally:
        for ping in pings:
            ping.stopping.set()
            if isinstance(ping, StreamingPing):
                ping.stop()
        for ping in pings:
            if ping.thread.ident is not None:
                ping.thread.join(timeout=4)
        disk.close()
        if watcher is not None:
            watcher.stop()
        if child is not None:
            if child.poll() is None:
                child.terminate()
            child.wait()


if __name__ == "__main__":
    def stop_monitor(*_):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, stop_monitor)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("interface", nargs="?", help="Optional network interface override")
    parser.add_argument("--json", action="store_true", help="Stream half-second samples for the Mac app")
    parser.add_argument("--interval", type=float, default=1.0,
                        help="Seconds between samples in --json mode (0.25 to 60)")
    args = parser.parse_args()
    try:
        monitor(args.interface, args.json, args.interval)
    except (KeyboardInterrupt, BrokenPipeError):
        pass
