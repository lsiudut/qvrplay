//! Local desktop resource monitor. Read only the aggregate counters and our
//! own processes, off the UI thread, when the header asks for an update.
use serde_json::{Value, json};
use std::sync::{LazyLock, mpsc};
use std::time::{Duration, Instant};

#[derive(Default)]
struct Sample {
    // All CPU counters use the same OS-specific time unit.
    total: Option<u64>,
    idle: Option<u64>,
    process: Option<u64>,
    worker: Option<(u32, u64)>,
    gpu: Option<Gpu>,
    // Physical memory in bytes.
    memory: Option<u64>,
    available: Option<u64>,
    resident: Option<u64>,
}

struct Gpu {
    device: String,
    idle: u8,
    at: Instant,
    // DRM clients may have multiple file descriptors for the same counters.
    engines: std::collections::HashMap<(u64, String), u64>,
}

impl Gpu {
    fn usage(&self, before: &Self) -> Option<f64> {
        let ns = self.at.checked_duration_since(before.at)?.as_nanos();
        if self.device != before.device || ns == 0 {
            return None;
        }
        // Concurrent engines can overlap. Report the busiest one.
        let mut totals = std::collections::HashMap::<&str, u64>::new();
        for (key, ticks) in &self.engines {
            if let Some(delta) = before
                .engines
                .get(key)
                .and_then(|old| ticks.checked_sub(*old))
            {
                let total = totals.entry(&key.1).or_default();
                *total = total.saturating_add(delta);
            }
        }
        Some((100.0 * *totals.values().max()? as f64 / ns as f64).min(100.0))
    }
}

impl Sample {
    fn report(&self, before: &Self) -> Value {
        let delta = |a: Option<u64>, b: Option<u64>| a?.checked_sub(b?);
        let elapsed = delta(self.total, before.total).filter(|&v| v > 0);
        let percent = |ticks: Option<u64>| -> Option<f64> {
            Some((100.0 * ticks? as f64 / elapsed? as f64).min(100.0))
        };
        let worker = match (self.worker, before.worker) {
            (Some((pid, t)), Some((old, prev))) if pid == old => t.saturating_sub(prev),
            _ => 0,
        };
        let used = delta(self.process, before.process).map(|t| t.saturating_add(worker));
        json!({"type":"resources", "idle":percent(delta(self.idle,before.idle)),
               "cpu":percent(used), "total":self.memory, "available":self.available,
               "gpuIdle": self.gpu.as_ref().map(|g| g.idle),
               "gpu": self.gpu.as_ref().zip(before.gpu.as_ref()).and_then(|(g,b)| g.usage(b)),
               "resident":self.resident})
    }
}

pub fn request() {
    static POLL: LazyLock<mpsc::SyncSender<()>> = LazyLock::new(|| {
        let (tx, rx) = mpsc::sync_channel(1);
        std::thread::spawn(move || {
            let mut last = Instant::now();
            let mut before = Sample::default();
            while rx.recv().is_ok() {
                if last.elapsed() > Duration::from_secs(3) {
                    before = Sample::default();
                }
                last = Instant::now();
                let current = sample();
                crate::emit(current.report(&before));
                before = current;
            }
        });
        tx
    });
    let _ = POLL.try_send(());
}

#[cfg(target_os = "linux")]
mod linux {
    use super::{Gpu, Instant, Sample};
    use std::{fs, io::Read};

    // The guest counters are already included in user and nice time.
    pub(super) fn cpu(line: &str) -> Option<(u64, u64)> {
        let mut fields = line.split_whitespace();
        if fields.next()? != "cpu" {
            return None;
        }
        let mut ticks = [0u64; 8];
        for field in &mut ticks {
            *field = fields.next()?.parse().ok()?;
        }
        Some((ticks.iter().sum(), ticks[3]))
    }

    pub(super) fn process_ticks(stat: &str) -> Option<u64> {
        // Field 2 (comm) may contain spaces and closing parentheses.
        let mut fields = stat.rsplit_once(')')?.1.split_whitespace();
        let user: u64 = fields.nth(11)?.parse().ok()?; // fields 14 and 15
        user.checked_add(fields.next()?.parse().ok()?)
    }

    pub(super) fn bytes(text: &str, key: &str) -> Option<u64> {
        text.lines()
            .find_map(|line| line.strip_prefix(key))?
            .split_whitespace()
            .next()?
            .parse::<u64>()
            .ok()?
            .checked_mul(1024)
    }

    fn process(path: &str) -> (Option<u64>, Option<u64>) {
        let ticks = fs::read_to_string(format!("{path}/stat"))
            .ok()
            .and_then(|s| process_ticks(&s));
        let rss = fs::read_to_string(format!("{path}/status"))
            .ok()
            .and_then(|s| bytes(&s, "VmRSS:"));
        (ticks, rss)
    }

    pub(super) fn counters(gpu: &mut Gpu, text: &str) {
        let field = |key: &str| {
            text.lines()
                .find_map(|line| line.strip_prefix(key))
                .map(str::trim)
        };
        if field("drm-pdev:") != Some(gpu.device.as_str()) {
            return;
        }
        let Some(client) = field("drm-client-id:").and_then(|v| v.parse::<u64>().ok()) else {
            return;
        };
        for line in text.lines() {
            let Some((engine, value)) = line
                .strip_prefix("drm-engine-")
                .and_then(|s| s.split_once(':'))
            else {
                continue;
            };
            if let Some(ns) = value
                .trim()
                .strip_suffix(" ns")
                .and_then(|v| v.parse().ok())
            {
                gpu.engines.insert((client, engine.into()), ns);
            }
        }
    }

    fn clients(gpu: &mut Gpu, path: &str) {
        let Ok(entries) = fs::read_dir(format!("{path}/fd")) else {
            return;
        };
        for entry in entries.flatten() {
            if fs::read_link(entry.path()).is_ok_and(|p| p.starts_with("/dev/dri")) {
                let info = std::path::Path::new(path)
                    .join("fdinfo")
                    .join(entry.file_name());
                if let Ok(text) = fs::read_to_string(info) {
                    counters(gpu, &text);
                }
            }
        }
    }

    fn gpu(pid: u32) -> Option<Gpu> {
        let mut cards: Vec<_> = fs::read_dir("/sys/class/drm")
            .ok()?
            .flatten()
            .filter_map(|e| {
                e.file_name()
                    .to_str()?
                    .strip_prefix("card")?
                    .parse::<u32>()
                    .ok()
            })
            .collect();
        cards.sort_unstable();
        for card in cards {
            let path = std::path::PathBuf::from(format!("/sys/class/drm/card{card}/device"));
            if fs::read_to_string(path.join("power/runtime_status"))
                .is_ok_and(|s| s.trim() == "suspended")
            {
                continue;
            }
            let Some(busy) = fs::read_to_string(path.join("gpu_busy_percent"))
                .ok()
                .and_then(|s| s.trim().parse::<u8>().ok())
                .filter(|v| *v <= 100)
            else {
                continue;
            };
            let mut gpu = Gpu {
                device: path.canonicalize().ok()?.file_name()?.to_str()?.into(),
                idle: 100 - busy,
                at: Instant::now(),
                engines: Default::default(),
            };
            clients(&mut gpu, "/proc/self");
            if pid != 0 {
                clients(&mut gpu, &format!("/proc/{pid}"));
            }
            return Some(gpu);
        }
        None
    }

    pub(super) fn sample() -> Sample {
        let mut line = String::new();
        let (total, idle) = fs::File::open("/proc/stat")
            .ok()
            .and_then(|f| f.take(512).read_to_string(&mut line).ok())
            .and_then(|_| cpu(&line))
            .unzip();
        let memory = fs::read_to_string("/proc/meminfo").unwrap_or_default();
        let (ticks, mut resident) = process("/proc/self");
        let pid = crate::detection::migraphx::worker_pid();
        let mut worker = None;
        if pid != 0 {
            let (time, rss) = process(&format!("/proc/{pid}"));
            worker = time.map(|v| (pid, v));
            resident = resident.map(|v| v + rss.unwrap_or(0));
        }
        Sample {
            total,
            idle,
            gpu: gpu(pid),
            process: ticks,
            worker,
            resident,
            memory: bytes(&memory, "MemTotal:"),
            available: bytes(&memory, "MemAvailable:"),
        }
    }
}

#[cfg(target_os = "linux")]
use linux::sample;

#[cfg(windows)]
fn sample() -> Sample {
    use windows_sys::Win32::{
        Foundation::FILETIME,
        System::{
            ProcessStatus::{K32GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS},
            SystemInformation::{GlobalMemoryStatusEx, MEMORYSTATUSEX},
            Threading::{GetCurrentProcess, GetProcessTimes, GetSystemTimes},
        },
    };
    fn ticks(t: FILETIME) -> u64 {
        (u64::from(t.dwHighDateTime) << 32) | u64::from(t.dwLowDateTime)
    }
    let mut result = Sample::default();
    let mut mem = MEMORYSTATUSEX {
        dwLength: size_of::<MEMORYSTATUSEX>() as u32,
        ..Default::default()
    };
    let mut usage = PROCESS_MEMORY_COUNTERS::default();
    let mut times = [FILETIME::default(); 4];
    let [idle, kernel, user, exit] = &mut times;
    // All output buffers are local. GetCurrentProcess returns a pseudo-handle.
    unsafe {
        if GetSystemTimes(idle, kernel, user) != 0 {
            result.total = Some(ticks(*kernel) + ticks(*user)); // kernel includes idle
            result.idle = Some(ticks(*idle));
        }
        let process = GetCurrentProcess();
        if GetProcessTimes(process, idle, exit, kernel, user) != 0 {
            result.process = Some(ticks(*kernel) + ticks(*user));
        }
        if GlobalMemoryStatusEx(&mut mem) != 0 {
            result.memory = Some(mem.ullTotalPhys);
            result.available = Some(mem.ullAvailPhys);
        }
        if K32GetProcessMemoryInfo(
            process,
            &mut usage,
            size_of::<PROCESS_MEMORY_COUNTERS>() as u32,
        ) != 0
        {
            result.resident = Some(usage.WorkingSetSize as u64);
        }
    }
    result
}

#[cfg(not(any(windows, target_os = "linux")))]
fn sample() -> Sample {
    Sample::default()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn both_percentages_use_whole_machine_capacity() {
        let mut first = Sample {
            total: Some(200),
            idle: Some(150),
            process: Some(10),
            worker: Some((7, 42)),
            ..Default::default()
        };
        let next = Sample {
            total: Some(600),
            idle: Some(450),
            process: Some(22),
            worker: Some((7, 50)),
            ..Default::default()
        };
        let report = next.report(&first);
        assert_eq!(report["idle"], 75.0);
        assert_eq!(report["cpu"], 5.0);
        first.worker = Some((8, 1));
        assert_eq!(next.report(&first)["cpu"], 3.0);
        assert!(next.report(&next)["cpu"].is_null());
        assert!(first.report(&next)["idle"].is_null());
        assert!(next.report(&Sample::default())["cpu"].is_null());
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn gpu_uses_distinct_clients_and_busiest_engine() {
        let mut gpu = Gpu {
            device: "pci".into(),
            idle: 75,
            at: Instant::now(),
            engines: Default::default(),
        };
        let mut before = Gpu {
            at: gpu.at - Duration::from_secs(1),
            device: gpu.device.clone(),
            idle: 80,
            engines: Default::default(),
        };
        for id in [1, 2, 2] {
            let header = format!("drm-pdev: pci\ndrm-client-id: {id}\n");
            linux::counters(
                &mut before,
                &format!("{header}drm-engine-gfx: 10 ns\ndrm-engine-dec: 0 ns"),
            );
            linux::counters(
                &mut gpu,
                &format!("{header}drm-engine-gfx: 100000010 ns\ndrm-engine-dec: 50000000 ns"),
            );
        }
        assert_eq!(gpu.usage(&before), Some(20.0));
        before.device.clear();
        assert_eq!(gpu.usage(&before), None);
        let report = Sample {
            gpu: Some(gpu),
            ..Default::default()
        }
        .report(&Sample::default());
        assert_eq!(report["gpuIdle"], 75);
        assert!(report["gpu"].is_null());
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn proc_fields_and_units() {
        assert_eq!(linux::cpu("cpu  1 2 3 40 5 6 7 8 1 2"), Some((72, 40)));
        assert_eq!(
            linux::process_ticks("1 (a ) b) R 4 5 6 7 8 9 10 11 12 13 140 15 16"),
            Some(155)
        );
        assert_eq!(
            linux::bytes("MemFree: 1 kB\nMemAvailable:  12 kB", "MemAvailable:"),
            Some(12288)
        );
        assert_eq!(linux::cpu("cpu 1"), None);
    }
}
