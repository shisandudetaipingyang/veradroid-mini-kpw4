#!/usr/bin/env python3
"""Functional + A/B benchmark for adaptive refresh scheduler (display/epd.c).
Usage: adaptive_bench.py <baseline_epd_bin> <adaptive_epd_bin>
"""
import os, re, subprocess, sys, tempfile, time

W, H = 1272, 1696
PAGE = W * H * 4
REF = re.compile(r'^\[(\d+)\] epd: (\d+)x(\d+)\+(\d+)\+(\d+) mode=(\d+) wfm=(\d+) full=(\d+) flash=(\d+)')
FRAME = re.compile(r'^\[(\d+)\] epd: frame .* diff=(\d+) us \((\d+) ms\)')
STATS = re.compile(r'adaptive=(\d+) state=(\d+) ema=(\d+)/(\d+)/(\d+) adapt_skip=(\d+) fastpage=(\d+)')
WFM_DU, WFM_DU4, WFM_REAGL = 1, 7, 6

fails = 0
def check(cond, msg):
    global fails
    print(('  ok   ' if cond else '  FAIL ') + msg)
    if not cond:
        fails += 1


class Bridge:
    def __init__(self, binary, extra=()):
        self.d = tempfile.mkdtemp(prefix='epdadapt-')
        self.shm = os.path.join(self.d, 'fb')
        self.fifo = os.path.join(self.d, 'epd.fifo')
        self.ctl = os.path.join(self.d, 'ctl')
        os.mkdir(self.ctl)
        open(os.path.join(self.ctl, 'timing'), 'w').close()
        with open(self.shm, 'wb') as f:
            f.write(b'\xff' * PAGE * 2)
        os.mkfifo(self.fifo)
        self.log = open(os.path.join(self.d, 'log'), 'w+')
        args = [binary, 'run', self.shm, self.fifo, self.ctl,
                '--w', str(W), '--h', str(H), '--contrast', '1.0', '--dither', '0',
                '--flash', '0', '--mode', '4', '--settle', '120', '--hold', '70',
                '--reagl-min', '30', '--anim-mode', '0', '--scroll-delay', '400'] + list(extra)
        self.p = subprocess.Popen(args, stderr=self.log, stdout=self.log)
        self.w = os.open(self.fifo, os.O_WRONLY)
        self.step = 0
        time.sleep(0.35)
        self.page(0)
        time.sleep(0.45)

    def send(self, *lines):
        os.write(self.w, ''.join(l + '\n' for l in lines).encode())

    def fill(self, y0, y1, x0=0, x1=W):
        self.step += 1
        row_a = bytes([0, 0, 0, 255]) * (x1 - x0)
        row_b = bytes([255, 255, 255, 255]) * (x1 - x0)
        with open(self.shm, 'r+b') as f:
            for y in range(y0, y1):
                f.seek(y * W * 4 + x0 * 4)
                f.write(row_a if (y + self.step * 7) % 24 < 6 else row_b)

    def page(self, n=0, small=False):
        if small:
            self.fill(800, 850, 600, 660)
        else:
            self.fill(0, H)
        self.send(f'P {n}')

    def mark(self):
        self.log.flush()
        return os.path.getsize(self.log.name)

    def parse(self, since):
        self.log.flush()
        with open(self.log.name) as f:
            f.seek(since)
            txt = f.read()
        refs, frames, stats = [], [], None
        for l in txt.splitlines():
            m = REF.match(l)
            if m:
                refs.append(dict(t=int(m[1]), w=int(m[2]), h=int(m[3]), wfm=int(m[7]), full=int(m[8]), flash=int(m[9])))
            mf = FRAME.match(l)
            if mf:
                frames.append(dict(t=int(mf[1]), diff_us=int(mf[2]), total_ms=int(mf[3])))
            ms = STATS.search(l)
            if ms:
                stats = dict(adaptive=int(ms[1]), state=int(ms[2]),
                             ema_du=int(ms[3]), ema_du4=int(ms[4]), ema_gray=int(ms[5]),
                             adapt_skip=int(ms[6]), fastpage=int(ms[7]))
        return refs, frames, stats, txt

    def close(self):
        try:
            self.send('QUIT')
        except OSError:
            pass
        try:
            self.p.wait(timeout=3)
        except subprocess.TimeoutExpired:
            self.p.kill()
        subprocess.call(['rm', '-rf', self.d])


def measure_interactive_dispatch(binary, extra, label):
    """Measure software dispatch latency (send -> epd push) for an interactive tap 180 ms after a screen update."""
    b = Bridge(binary, extra)
    latencies = []
    for _ in range(5):
        # Prime last_draw_ms with a full screen update (simulates active page/UI settled 180 ms ago)
        b.page(0, small=False)
        time.sleep(0.18)
        m = b.mark()
        t0 = int(time.monotonic() * 1000)
        b.send('TOUCH')
        b.page(0, small=True)
        # Wait for refresh to land
        deadline = time.monotonic() + 1.0
        dt = None
        while time.monotonic() < deadline:
            refs, _, _, _ = b.parse(m)
            if refs:
                dt = int(time.monotonic() * 1000) - t0
                break
            time.sleep(0.005)
        latencies.append(dt if dt is not None else 1000)
        time.sleep(0.45)
    b.close()
    avg = sum(latencies) / len(latencies)
    print(f'  [bench] {label} interactive tap dispatch: {latencies} ms (avg {avg:.1f} ms)')
    return avg


def measure_scroll_burst(binary, extra, vel, label):
    """Push 30 frames at ~30 Hz during SCROLL 1 and measure diff_count (CPU pixel work) and update count."""
    b = Bridge(binary, extra)
    m = b.mark()
    b.send('SCROLL 1')
    if vel is not None:
        b.send(f'VEL {vel}')
    time.sleep(0.02)
    for i in range(30):
        b.page(0)
        time.sleep(0.03)
    b.send('SCROLL 0')
    time.sleep(0.9)
    b.send('STATS')
    time.sleep(0.08)
    refs, frames, stats, txt = b.parse(m)
    b.close()
    du = [r for r in refs if r['wfm'] == WFM_DU]
    clean = [r for r in refs if r['wfm'] == WFM_REAGL and r['full']]
    print(f'  [bench] {label}: frames_diffed={len(frames)}/30, du_sent={len(du)}, clean={len(clean)}, stats={stats}')
    return len(frames), len(du), len(clean), stats, txt


def measure_row_bounded_dispatch(binary, extra, label):
    """Measure real hwc_kindle dirty-row (P 0 800 850) interactive tap dispatch with sub-ms precision."""
    b = Bridge(binary, extra)
    latencies = []
    for _ in range(5):
        b.page(0, small=False)
        time.sleep(0.18)
        m = b.mark()
        b.fill(800, 850, 600, 660)
        t0 = time.monotonic()
        b.send('TOUCH', 'P 0 800 850')
        deadline = time.monotonic() + 1.0
        dt = None
        while time.monotonic() < deadline:
            refs, _, _, _ = b.parse(m)
            if refs:
                dt = (time.monotonic() - t0) * 1000.0
                break
            time.sleep(0.0001)
        latencies.append(round(dt, 2) if dt is not None else 1000.0)
        time.sleep(0.45)
    b.close()
    avg = sum(latencies) / len(latencies)
    print(f'  [bench] {label} hwc_kindle P 0 800 850 dispatch: {latencies} ms (avg {avg:.2f} ms)')
    return avg


def main():
    base_bin, adapt_bin = sys.argv[1], sys.argv[2]

    print('== 1. Functional: Idle 0 fps + EMA self-calibration + fast_page')
    b = Bridge(adapt_bin, ['--adaptive', '1'])
    m = b.mark()
    time.sleep(0.6)
    b.send('STATS')
    time.sleep(0.08)
    refs, _, stats, _ = b.parse(m)
    check(len(refs) == 0, f'idle 600 ms produces 0 refreshes (got {len(refs)})')
    check(stats and stats['adaptive'] == 1 and stats['state'] == 0, f'idle state is AS_IDLE=0 ({stats})')

    # Page turn after TOUCH -> fast_page bypasses settle/hold
    b.page(0, small=True); time.sleep(0.15)
    m = b.mark()
    b.send('TOUCH')
    b.page(0)
    time.sleep(0.45)
    b.send('STATS')
    time.sleep(0.08)
    refs, _, stats, _ = b.parse(m)
    check(len(refs) >= 1 and stats and stats['fastpage'] >= 1, f'fast_page triggered after TOUCH ({stats})')

    # EMA DU self-calibration (fbinkstub sleeps 135 ms for DU; initial ema_du_ms=180 -> should converge <= 155)
    b.send('SCROLL 1', 'VEL 100'); time.sleep(0.02)
    for _ in range(5):
        b.page(0)
        time.sleep(0.22)
    b.send('SCROLL 0'); time.sleep(0.6)
    m = b.mark(); b.send('STATS'); time.sleep(0.08)
    _, _, stats, _ = b.parse(m)
    check(stats and stats['ema_du'] <= 155, f'EMA DU self-calibrated toward stub 135ms (ema_du={stats["ema_du"] if stats else None})')
    b.close()

    print('== 2. A/B Benchmark A: Interactive Tap Dispatch Latency (Baseline vs Adaptive)')
    base_lat = measure_interactive_dispatch(base_bin, ['--mode', '0'], 'Baseline (ADAPTIVE 0)')
    adapt_lat = measure_interactive_dispatch(adapt_bin, ['--adaptive', '1'], 'Adaptive (ADAPTIVE 1)')
    speedup_a = base_lat / max(adapt_lat, 1.0)
    print(f'  ==> Dispatch latency speedup: {speedup_a:.1f}x ({base_lat:.1f} ms -> {adapt_lat:.1f} ms)')
    check(speedup_a >= 10.0, f'Interactive dispatch latency >= 10x faster ({speedup_a:.1f}x)')

    print('== 2b. A/B Benchmark A2: Real hwc_kindle Dirty-Row (P 0 800 850) Tap Dispatch (Target >= 100x)')
    base_rb = measure_row_bounded_dispatch(base_bin, ['--mode', '0'], 'Baseline (ADAPTIVE 0)')
    adapt_rb = measure_row_bounded_dispatch(adapt_bin, ['--adaptive', '1'], 'Adaptive v3 (ADAPTIVE 1)')
    speedup_rb = base_rb / max(adapt_rb, 0.1)
    print(f'  ==> hwc_kindle dirty-row dispatch speedup: {speedup_rb:.1f}x ({base_rb:.2f} ms -> {adapt_rb:.2f} ms)')
    check(speedup_rb >= 100.0, f'hwc_kindle dirty-row interactive dispatch >= 100x faster ({speedup_rb:.1f}x)')

    print('== 3. A/B Benchmark B: Fast Scroll 30-frame Burst O(1) Coalesce (Baseline vs Adaptive)')
    b_diff, b_du, _, _, _ = measure_scroll_burst(base_bin, ['--mode', '0'], None, 'Baseline (ADAPTIVE 0)')
    s_diff, s_du, s_cln, s_st, _ = measure_scroll_burst(adapt_bin, ['--adaptive', '1'], 150, 'Adaptive slow (VEL 150)')
    f_diff, f_du, f_cln, f_st, _ = measure_scroll_burst(adapt_bin, ['--adaptive', '1'], 1200, 'Adaptive fast (VEL 1200)')
    check(f_st and f_st['adapt_skip'] >= 20, f'Fast scroll O(1) skipped >= 20/30 frames pre-diff (skipped={f_st["adapt_skip"] if f_st else 0})')
    check(f_du <= s_du, f'Inverted velocity mapping: fast fling sends <= slow drag updates (fast={f_du} vs slow={s_du})')
    check(f_cln == 1, f'Fast scroll triggers exactly 1 clean 16-gray pass after lift (clean={f_cln})')
    cpu_reduction = b_diff / max(f_diff, 1)
    print(f'  ==> Fast-scroll pixel-diff CPU work reduction: {cpu_reduction:.1f}x ({b_diff} -> {f_diff} full-frame diffs)')
    check(cpu_reduction >= 4.0, f'Fast-scroll pixel-diff work reduced >= 4x ({cpu_reduction:.1f}x)')

    print(f'\nSummary: fails={fails}')
    sys.exit(1 if fails else 0)


if __name__ == '__main__':
    main()
