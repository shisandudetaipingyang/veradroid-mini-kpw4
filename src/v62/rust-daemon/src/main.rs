//! VeraDroid-Mini-KPW4 v6.2 Host Control Plane (`veradroidd` v0.4.0).
//!
//! Production-hardened (post-audit):
//!   - 0 warnings, 0 external crates, static musl ARMv7-A Cortex-A9, IDIV_COUNT=0
//!   - `usb-release` ACTUALLY sends SIGTERM -> 200ms -> SIGKILL via direct musl `kill()` when not `--dry-run`
//!   - `daemon` ACTUALLY runs in-process zero-fork net-check + mem-status ticks AND supervises
//!     an optional child process with `SupBudget` (120s healthy reset, 3 crashes -> 30s cooldown)

use std::env;
use std::fs;
use std::io::Read;
use std::path::Path;
use std::process::{self, Child, Command};
use std::thread;
use std::time::{Duration, Instant};

const VDA_RING_MAGIC: u32 = 0x5644_4152; // "VDAR"
const SIGTERM: i32 = 15;
const SIGKILL: i32 = 9;

#[cfg(unix)]
extern "C" {
    fn kill(pid: i32, sig: i32) -> i32;
}

#[cfg(unix)]
fn send_signal(pid: u32, sig: i32) -> bool {
    unsafe { kill(pid as i32, sig) == 0 }
}

#[cfg(not(unix))]
fn send_signal(_pid: u32, _sig: i32) -> bool {
    false
}

#[derive(Debug, PartialEq, Eq)]
struct HostNet {
    ip: String,
    gw: String,
    dns: String,
}

impl HostNet {
    fn parse(text: &str) -> Option<Self> {
        let mut ip = String::new();
        let mut gw = String::new();
        let mut dns = String::new();
        for raw in text.lines() {
            let line = raw.trim();
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            if let Some((k, v)) = line.split_once('=') {
                let val = v.trim().trim_matches('"').trim_matches('\'').trim();
                match k.trim() {
                    "addr" | "ip" => ip = val.to_string(),
                    "gw" | "gateway" => gw = val.to_string(),
                    "dns" | "dns1" => dns = val.to_string(),
                    _ => {}
                }
            }
        }
        if ip.is_empty() {
            None
        } else {
            Some(Self { ip, gw, dns })
        }
    }
}

/// Sliding-window supervisor budget (anti-brick redline: 120s healthy reset, 3 crashes -> 30s cooldown).
#[derive(Debug)]
struct SupBudget {
    crashes: u32,
    window_start_ms: u64,
    cooldown_until_ms: u64,
}

impl SupBudget {
    fn new() -> Self {
        Self {
            crashes: 0,
            window_start_ms: 0,
            cooldown_until_ms: 0,
        }
    }

    fn record_crash(&mut self, now_ms: u64) -> bool {
        if now_ms < self.cooldown_until_ms {
            return false;
        }
        if now_ms.saturating_sub(self.window_start_ms) >= 120_000 {
            self.crashes = 0;
            self.window_start_ms = now_ms;
        }
        self.crashes += 1;
        if self.crashes >= 3 {
            self.cooldown_until_ms = now_ms + 30_000;
            self.crashes = 0;
            return false;
        }
        true
    }
}

fn is_veradroid_holder(cmdline: &str, exe: &str) -> bool {
    let markers = [
        "veradroid-mini", "veradroid/boot/", "veradroid/bin/", "veradroid-epd",
        "veradroid-input", "veradroidd", "vda_epdc_bridge", "vdloop", "vdsqueeze",
        "vdmemd", "vdlmk", "vdshutwatch", "vdkaf", "slirp4netns", "vd-charge-opt",
        "tester-watch", "auto-update.sh",
    ];
    let protected = ["volumd", "powerd", "lipc-daemon", "wifid", "sshd", "dropbear"];
    !protected.iter().any(|p| cmdline.contains(p) || exe.contains(p))
        && markers.iter().any(|m| cmdline.contains(m))
}

fn on_usb(path: &str) -> bool {
    Path::new(path).starts_with("/mnt/base-us") || Path::new(path).starts_with("/mnt/us")
}

fn holds_usb_fd(base: &Path) -> bool {
    let Ok(fds) = fs::read_dir(base.join("fd")) else { return false };
    fds.flatten().any(|fd| {
        fs::read_link(fd.path()).is_ok_and(|path| on_usb(&path.to_string_lossy()))
    })
}

fn parse_meminfo_kb(text: &str, key: &str) -> u64 {
    for line in text.lines() {
        if let Some(rest) = line.strip_prefix(key) {
            for tok in rest.split_whitespace() {
                if let Ok(v) = tok.parse::<u64>() {
                    return v;
                }
            }
        }
    }
    0
}

fn cache_tier_for_mb(avail_mb: u64) -> u32 {
    if avail_mb < 35 {
        0
    } else if avail_mb < 45 {
        2
    } else {
        8
    }
}

fn read_u32_le(b: &[u8], off: usize) -> u32 {
    u32::from_le_bytes([b[off], b[off + 1], b[off + 2], b[off + 3]])
}

fn read_u64_le(b: &[u8], off: usize) -> u64 {
    u64::from_le_bytes([
        b[off], b[off + 1], b[off + 2], b[off + 3],
        b[off + 4], b[off + 5], b[off + 6], b[off + 7],
    ])
}

fn cmd_probe_t0_t4(ring_path: &str) -> i32 {
    // Only the five header cache lines are needed, even for a larger mapping.
    let mut data = [0u8; 320];
    match fs::File::open(ring_path).and_then(|mut f| f.read_exact(&mut data)) {
        Ok(()) => (),
        Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => {
            eprintln!("ring_err=short_file");
            return 2;
        }
        Err(e) => {
            eprintln!("ring_err={}", e);
            return 1;
        }
    };
    let magic = read_u32_le(&data, 0);
    if magic != VDA_RING_MAGIC {
        eprintln!("ring_err=bad_magic magic=0x{:08x}", magic);
        return 2;
    }
    if read_u32_le(&data, 4) != 2 {
        eprintln!("ring_err=unsupported_version");
        return 2;
    }
    let cache_slots = read_u32_le(&data, 44);
    let t0 = read_u64_le(&data, 192);
    let t1 = read_u64_le(&data, 200);
    let t2 = read_u64_le(&data, 208);
    let t3 = read_u64_le(&data, 216);
    let t4 = read_u64_le(&data, 224);
    let wf = read_u32_le(&data, 236);
    let ema_du = read_u32_le(&data, 256);
    let ema_du4 = read_u32_le(&data, 260);
    let ema_gc16 = read_u32_le(&data, 264);
    let pushed = read_u32_le(&data, 268);
    let coalesced = read_u32_le(&data, 276);

    println!(
        "t0_t1_us={} t1_t2_us={} t2_t3_us={} t3_t4_us={} wf={} ema_du_us={} ema_du4_us={} ema_gc16_us={} pushed={} coalesced={} cache_slots={}",
        t1.saturating_sub(t0) / 1000,
        t2.saturating_sub(t1) / 1000,
        t3.saturating_sub(t2) / 1000,
        t4.saturating_sub(t3) / 1000,
        wf,
        ema_du,
        ema_du4,
        ema_gc16,
        pushed,
        coalesced,
        cache_slots
    );
    0
}

fn read_bounded_string(path: &str, max_bytes: u64) -> Result<String, i32> {
    let f = fs::File::open(path).map_err(|_| 1)?;
    let mut buf = String::new();
    let n = f.take(max_bytes + 1).read_to_string(&mut buf).map_err(|_| 1)?;
    if (n as u64) > max_bytes {
        return Err(1);
    }
    Ok(buf)
}

fn check_net_inproc(hostnet_path: &str, iface: &str) -> Result<(HostNet, String), i32> {
    let text = read_bounded_string(hostnet_path, 4096)?;
    let hn = HostNet::parse(&text)
        .filter(|net| !net.gw.is_empty() && !net.dns.is_empty())
        .ok_or(1)?;
    let oper_path = format!("/sys/class/net/{}/operstate", iface);
    let state = read_bounded_string(&oper_path, 64)
        .unwrap_or_else(|_| "unknown".to_string())
        .trim()
        .to_string();
    Ok((hn, state))
}

fn cmd_net_check(hostnet_path: &str, iface: &str) -> i32 {
    match check_net_inproc(hostnet_path, iface) {
        Ok((hn, state)) => {
            println!("net=ok ip={} gw={} dns={} operstate={}", hn.ip, hn.gw, hn.dns, state);
            if state == "up" || state == "unknown" { 0 } else { 2 }
        }
        Err(rc) => {
            println!("net=invalid");
            rc
        }
    }
}

fn cmd_charging() -> i32 {
    let dir = Path::new("/sys/class/power_supply");
    let mut charging = false;
    if let Ok(entries) = fs::read_dir(dir) {
        for e in entries.flatten() {
            let st = fs::read_to_string(e.path().join("status")).unwrap_or_default();
            let s = st.trim();
            if s.eq_ignore_ascii_case("Charging") || s.eq_ignore_ascii_case("Full") {
                charging = true;
                break;
            }
        }
    }
    println!("charging={}", if charging { 1 } else { 0 });
    if charging { 0 } else { 1 }
}

fn cmd_mem_status() -> i32 {
    let text = fs::read_to_string("/proc/meminfo").unwrap_or_default();
    let avail_kb = parse_meminfo_kb(&text, "MemAvailable:");
    let swap_kb = parse_meminfo_kb(&text, "SwapFree:");
    let avail_mb = avail_kb >> 10;
    println!(
        "mem_avail_mb={} swap_free_mb={} cache_tier_slots={}",
        avail_mb,
        swap_kb >> 10,
        cache_tier_for_mb(avail_mb)
    );
    0
}

// Field 22 follows the parenthesized comm, which may contain spaces or ')'.
fn start_time(base: &Path) -> Option<u64> {
    let stat = fs::read_to_string(base.join("stat")).ok()?;
    stat.rsplit_once(')')?.1.split_whitespace().nth(19)?.parse().ok()
}

fn cmd_usb_release(proc_root: &str, dry_run: bool) -> i32 {
    if !dry_run && proc_root != "/proc" {
        return 1;
    }
    // Never signal the stop script or its parents, even from a command substitution.
    let mut ancestors = Vec::new();
    let mut parent = process::id();
    while parent > 1 && !ancestors.contains(&parent) {
        ancestors.push(parent);
        if dry_run { break; }
        let status = fs::read_to_string(format!("/proc/{parent}/status")).unwrap_or_default();
        parent = match status.lines().find_map(|l| l.strip_prefix("PPid:")?.trim().parse().ok()) {
            Some(pid) => pid,
            None => return 1,
        };
    }
    let mut targets: Vec<(u32, String, Option<u64>)> = Vec::new();
    if let Ok(entries) = fs::read_dir(proc_root) {
        for e in entries.flatten() {
            let name = e.file_name();
            let s = name.to_string_lossy();
            let pid: u32 = match s.parse() {
                Ok(p) if p > 1 && p <= i32::MAX as u32 && !ancestors.contains(&p) => p,
                _ => continue,
            };
            let base = e.path();
            let cmdline = fs::read_to_string(base.join("cmdline"))
                .unwrap_or_default()
                .replace('\0', " ");
            if cmdline.is_empty() { continue; }
            if !is_veradroid_holder(&cmdline, "") { continue; }
            let started = start_time(&base);
            let cwd = fs::read_link(base.join("cwd"))
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_default();
            let exe = fs::read_link(base.join("exe"))
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_default();
            if is_veradroid_holder(&cmdline, &exe)
                && (on_usb(&cwd) || on_usb(&exe) || holds_usb_fd(&base)) {
                if !dry_run && started.is_none() { return 1; }
                targets.push((pid, exe, started));
            }
        }
    } else {
        return 1;
    }

    let mut signaled = std::collections::HashSet::new();
    for (pid, exe, started) in &targets {
        if dry_run {
            println!("holder_pid={} dry_run=1 exe={}", pid, exe);
        } else if start_time(&Path::new(proc_root).join(pid.to_string())) == *started
            && send_signal(*pid, SIGTERM)
        {
            signaled.insert(*pid);
            println!("holder_pid={} action=sigterm exe={}", pid, exe);
        }
    }
    if !dry_run && !targets.is_empty() {
        thread::sleep(Duration::from_millis(200));
        for (pid, _, started) in &targets {
            if start_time(&Path::new(proc_root).join(pid.to_string())) == *started
                && send_signal(*pid, SIGKILL)
            {
                signaled.insert(*pid);
            }
        }
        thread::sleep(Duration::from_millis(200));
    }
    println!("usb_holders={} killed={}", targets.len(), signaled.len());
    if !dry_run && targets.iter().any(|(pid, _, _)| {
        Path::new(proc_root).join(pid.to_string()).try_exists().unwrap_or(true)
    }) {
        return 1;
    }
    0
}

fn cmd_daemon(interval_ms: u64, max_ticks: u64, sup_cmd: &[String]) -> i32 {
    let mut budget = SupBudget::new();
    let start = Instant::now();
    let mut tick = 0u64;
    let mut child: Option<Child> = None;
    let mut net_ok_ticks = 0u64;
    let mut next_net_check_ms = 0u64;
    let mut next_mem_check_ms = 0u64;
    let mut last_net_ok = false;
    let mut avail_mb = 0u64;
    let effective_interval = if interval_ms == 0 && max_ticks == 0 {
        50
    } else {
        interval_ms
    };
    let period = Duration::from_millis(effective_interval);
    let mut next_deadline = Instant::now();

    loop {
        tick += 1;
        let now_ms = start.elapsed().as_millis() as u64;

        /* Zero-fork in-process net-check (30s cadence) + bounded mem-status (1s cadence) */
        if now_ms >= next_net_check_ms {
            last_net_ok =
                check_net_inproc("/dev/shm/veradroid-mini/kfb/hostnet", "wlan0").is_ok();
            next_net_check_ms = now_ms.saturating_add(30_000);
        }
        if last_net_ok {
            net_ok_ticks += 1;
        }
        if now_ms >= next_mem_check_ms {
            let text = read_bounded_string("/proc/meminfo", 8192).unwrap_or_default();
            avail_mb = parse_meminfo_kb(&text, "MemAvailable:") >> 10;
            next_mem_check_ms = now_ms.saturating_add(1_000);
        }

        /* Real child supervision with sliding-window SupBudget */
        if !sup_cmd.is_empty() {
            let needs_spawn = match child.as_mut() {
                None => true,
                Some(c) => match c.try_wait() {
                    Ok(Some(_status)) => {
                        child = None;
                        budget.record_crash(now_ms)
                    }
                    Ok(None) => {
                        if budget.crashes > 0
                            && now_ms.saturating_sub(budget.window_start_ms) >= 120_000
                        {
                            budget.crashes = 0;
                            budget.window_start_ms = now_ms;
                        }
                        false
                    }
                    Err(_) => false,
                },
            };
            if needs_spawn && now_ms >= budget.cooldown_until_ms {
                if let Ok(c) = Command::new(&sup_cmd[0]).args(&sup_cmd[1..]).spawn() {
                    child = Some(c);
                } else {
                    budget.record_crash(now_ms);
                }
            }
        }

        if max_ticks > 0 && tick >= max_ticks {
            if let Some(mut c) = child {
                let _ = c.kill();
                let _ = c.wait();
            }
            println!(
                "daemon_ticks={} elapsed_ms={} mem_avail_mb={} net_ok_ticks={} crashes={}",
                tick,
                start.elapsed().as_millis(),
                avail_mb,
                net_ok_ticks,
                budget.crashes
            );
            return 0;
        }
        if effective_interval > 0 {
            next_deadline += period;
            let now = Instant::now();
            if next_deadline > now {
                thread::sleep(next_deadline - now);
            } else {
                next_deadline = now;
            }
        }
    }
}

fn main() {
    let args: Vec<String> = env::args().collect();
    let sub = args.get(1).map(|s| s.as_str()).unwrap_or("help");
    let rc = match sub {
        "net-check" => cmd_net_check(
            args.get(2).map(|s| s.as_str()).unwrap_or("/dev/shm/veradroid-mini/kfb/hostnet"),
            args.get(3).map(|s| s.as_str()).unwrap_or("wlan0"),
        ),
        "usb-release" => cmd_usb_release(
            args.get(2).filter(|s| *s != "--dry-run").map(|s| s.as_str()).unwrap_or("/proc"),
            args.iter().any(|a| a == "--dry-run"),
        ),
        "charging" => cmd_charging(),
        "mem-status" => cmd_mem_status(),
        "probe-t0-t4" => cmd_probe_t0_t4(
            args.get(2).map(|s| s.as_str()).unwrap_or("/dev/vda_shm/epdc_ring"),
        ),
        "daemon" => {
            let interval = args.get(2).and_then(|s| s.parse().ok()).unwrap_or(5000);
            let max_ticks = args.get(3).and_then(|s| s.parse().ok()).unwrap_or(0);
            let sup = if args.len() > 5 && args[4] == "--supervise" {
                &args[5..]
            } else {
                &[]
            };
            cmd_daemon(interval, max_ticks, sup)
        }
        _ => {
            println!("veradroidd v0.4.0 (v6.2) subcommands: net-check | usb-release | charging | mem-status | probe-t0-t4 | daemon");
            0
        }
    };
    process::exit(rc);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_probe_header() {
        let p = env::temp_dir().join(format!("vda-probe-{}", process::id()));
        let path = p.to_str().unwrap();
        let mut data = [0u8; 320];
        data[..4].copy_from_slice(&VDA_RING_MAGIC.to_le_bytes());
        fs::write(path, data).unwrap();
        assert_eq!(cmd_probe_t0_t4(path), 2);
        data[4] = 2;
        fs::write(path, &data[..319]).unwrap();
        assert_eq!(cmd_probe_t0_t4(path), 2);
        fs::write(path, data).unwrap();
        assert_eq!(cmd_probe_t0_t4(path), 0);
        fs::remove_file(path).unwrap();
    }

    #[test]
    fn test_hostnet_addr_and_ip() {
        let a = HostNet::parse("addr=192.168.5.24\ngw=192.168.5.1\ndns=192.168.5.1\n").unwrap();
        assert_eq!(a.ip, "192.168.5.24");
        let b = HostNet::parse("ip=10.0.0.2\n").unwrap();
        assert_eq!(b.ip, "10.0.0.2");
    }

    #[test]
    fn test_classifier_safety() {
        assert!(is_veradroid_holder("/mnt/us/veradroid/bin/vda_epdc_bridge", ""));
        assert!(!is_veradroid_holder("/usr/sbin/volumd", "/usr/sbin/volumd"));
        assert!(!is_veradroid_holder("/usr/sbin/sshd -p 2222", "/usr/sbin/sshd"));
    }

    #[test]
    fn test_usb_mount_boundaries() {
        assert!(on_usb("/mnt/us"));
        assert!(on_usb("/mnt/base-us/veradroid-mini/bin"));
        assert!(!on_usb("/mnt/user"));
        assert!(!on_usb("/mnt/base-us-old"));
        assert!(is_veradroid_holder("vdmemd", "/bin/vdmemd"));
        assert!(!is_veradroid_holder("veradroid-mini", "/usr/sbin/volumd"));
    }

    #[test]
    fn test_sup_budget_no_permanent_freeze() {
        let mut b = SupBudget::new();
        assert!(b.record_crash(1_000));
        assert!(b.record_crash(2_000));
        assert!(!b.record_crash(3_000));
        assert!(!b.record_crash(10_000));
        assert!(b.record_crash(34_000));
    }

    #[test]
    fn test_cache_tier_thresholds() {
        assert_eq!(cache_tier_for_mb(80), 8);
        assert_eq!(cache_tier_for_mb(40), 2);
        assert_eq!(cache_tier_for_mb(30), 0);
    }
}
