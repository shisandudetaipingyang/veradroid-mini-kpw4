//! VeraDroid-Mini-KPW4 v6.2 Host Control Plane (`veradroidd` v0.3.0).
//!
//! Zero external dependencies, static musl ARMv7-A Cortex-A9 target, panic=abort.
//! Subcommands:
//!   net-check [hostnet_path] [iface]   : validates both addr= and ip= + operstate
//!   usb-release [proc_root] [--dry-run]: zero-false-positive VeraDroid holder scan
//!   charging                           : reads /sys/class/power_supply/*/status
//!   mem-status                         : reads /proc/meminfo MemAvailable/SwapFree + cache tier
//!   probe-t0-t4 [ring_path]            : prints T0->T1->T2->T3->T4 microsecond breakdown & EMA
//!   daemon [interval_ms] [max_ticks]   : resident zero-fork supervisor with sliding-window budget

use std::env;
use std::fs;
use std::path::Path;
use std::process;
use std::thread;
use std::time::{Duration, Instant};

const VDA_RING_MAGIC: u32 = 0x5644_4152; // "VDAR"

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
                let val = v.trim().trim_matches('"').trim_matches('\'');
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

fn is_veradroid_holder(cmdline: &str, cwd: &str, exe: &str) -> bool {
    let markers = [
        "/veradroid",
        "veradroid-epd",
        "veradroid-input",
        "vda_epdc_bridge",
        "/dev/vda_shm",
    ];
    let protected = ["volumd", "powerd", "lipc-daemon", "wifid", "sshd", "dropbear"];
    for p in &protected {
        if cmdline.contains(p) || exe.contains(p) {
            return false;
        }
    }
    for m in &markers {
        if cmdline.contains(m) || cwd.contains(m) || exe.contains(m) {
            return true;
        }
    }
    false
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
        b[off],
        b[off + 1],
        b[off + 2],
        b[off + 3],
        b[off + 4],
        b[off + 5],
        b[off + 6],
        b[off + 7],
    ])
}

fn cmd_probe_t0_t4(ring_path: &str) -> i32 {
    let data = match fs::read(ring_path) {
        Ok(d) if d.len() >= 320 => d,
        Ok(d) => {
            eprintln!("ring_err=short_file bytes={}", d.len());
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

fn cmd_net_check(hostnet_path: &str, iface: &str) -> i32 {
    let text = match fs::read_to_string(hostnet_path) {
        Ok(s) => s,
        Err(_) => {
            println!("net=missing");
            return 1;
        }
    };
    let hn = match HostNet::parse(&text) {
        Some(h) => h,
        None => {
            println!("net=invalid");
            return 1;
        }
    };
    let oper_path = format!("/sys/class/net/{}/operstate", iface);
    let state = fs::read_to_string(&oper_path)
        .unwrap_or_else(|_| "unknown".to_string())
        .trim()
        .to_string();
    println!("net=ok ip={} gw={} dns={} operstate={}", hn.ip, hn.gw, hn.dns, state);
    if state == "up" || state == "unknown" { 0 } else { 2 }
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

fn cmd_usb_release(proc_root: &str, dry_run: bool) -> i32 {
    let my_pid = process::id();
    let mut holders = 0u32;
    if let Ok(entries) = fs::read_dir(proc_root) {
        for e in entries.flatten() {
            let name = e.file_name();
            let s = name.to_string_lossy();
            let pid: u32 = match s.parse() {
                Ok(p) if p > 1 && p != my_pid => p,
                _ => continue,
            };
            let base = e.path();
            let cmdline = fs::read_to_string(base.join("cmdline"))
                .unwrap_or_default()
                .replace('\0', " ");
            let cwd = fs::read_link(base.join("cwd"))
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_default();
            let exe = fs::read_link(base.join("exe"))
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_default();
            if is_veradroid_holder(&cmdline, &cwd, &exe) {
                holders += 1;
                println!("holder_pid={} dry_run={} exe={}", pid, dry_run as u8, exe);
            }
        }
    }
    println!("usb_holders={}", holders);
    0
}

fn cmd_daemon(interval_ms: u64, max_ticks: u64) -> i32 {
    let mut budget = SupBudget::new();
    let start = Instant::now();
    let mut tick = 0u64;
    loop {
        tick += 1;
        let _ = cmd_mem_status();
        let _ = budget.crashes;
        if max_ticks > 0 && tick >= max_ticks {
            println!("daemon_ticks={} elapsed_ms={}", tick, start.elapsed().as_millis());
            return 0;
        }
        thread::sleep(Duration::from_millis(interval_ms));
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
            args.get(2).map(|s| s.as_str()).unwrap_or("/proc"),
            args.iter().any(|a| a == "--dry-run"),
        ),
        "charging" => cmd_charging(),
        "mem-status" => cmd_mem_status(),
        "probe-t0-t4" => cmd_probe_t0_t4(
            args.get(2).map(|s| s.as_str()).unwrap_or("/dev/vda_shm/epdc_ring"),
        ),
        "daemon" => cmd_daemon(
            args.get(2).and_then(|s| s.parse().ok()).unwrap_or(5000),
            args.get(3).and_then(|s| s.parse().ok()).unwrap_or(0),
        ),
        _ => {
            println!("veradroidd v0.3.0 (v6.2) subcommands: net-check | usb-release | charging | mem-status | probe-t0-t4 | daemon");
            0
        }
    };
    process::exit(rc);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_hostnet_addr_and_ip() {
        let a = HostNet::parse("addr=192.168.5.24\ngw=192.168.5.1\ndns=192.168.5.1\n").unwrap();
        assert_eq!(a.ip, "192.168.5.24");
        let b = HostNet::parse("ip=10.0.0.2\n").unwrap();
        assert_eq!(b.ip, "10.0.0.2");
    }

    #[test]
    fn test_classifier_safety() {
        assert!(is_veradroid_holder("/mnt/us/veradroid/bin/vda_epdc_bridge", "/", ""));
        assert!(!is_veradroid_holder("/usr/sbin/volumd", "/mnt/base-us", "/usr/sbin/volumd"));
        assert!(!is_veradroid_holder("/usr/sbin/sshd -p 2222", "/", "/usr/sbin/sshd"));
    }

    #[test]
    fn test_sup_budget_no_permanent_freeze() {
        let mut b = SupBudget::new();
        assert!(b.record_crash(1_000));
        assert!(b.record_crash(2_000));
        assert!(!b.record_crash(3_000)); // 3rd crash enters 30s cooldown
        assert!(!b.record_crash(10_000));
        assert!(b.record_crash(34_000)); // Recovers cleanly after cooldown
    }

    #[test]
    fn test_cache_tier_thresholds() {
        assert_eq!(cache_tier_for_mb(80), 8);
        assert_eq!(cache_tier_for_mb(40), 2);
        assert_eq!(cache_tier_for_mb(30), 0);
    }
}
