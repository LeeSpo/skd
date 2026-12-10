//! Remote monitoring and log parsing shared by the Tauri commands and the
//! UniFFI bridge.
//!
//! Every function here takes an [`SshClient`] plus the detected [`OsInfo`] and
//! returns a typed result. Keeping the command building and the parsing in one
//! ungated module means the Tauri commands and the native app cannot drift
//! apart.

use crate::os_detect::OsInfo;
use crate::shell_integration::shell_quote;
use crate::ssh::SshClient;
use anyhow::Result;
use regex::Regex;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::sync::LazyLock;
use std::time::Duration;

#[derive(Debug, Serialize, Deserialize)]
#[cfg_attr(feature = "native-prototype", derive(uniffi::Record))]
pub struct MemoryStats {
    pub total: u64,
    pub used: u64,
}

#[derive(Debug, Serialize, Deserialize)]
#[cfg_attr(feature = "native-prototype", derive(uniffi::Record))]
pub struct SystemStats {
    pub cpu_percent: f64,
    pub memory: MemoryStats,
    pub swap: MemoryStats,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct ProcessInfo {
    pub pid: String,
    pub user: String,
    pub cpu: String,
    pub mem: String,
    pub command: String,
}

#[derive(Debug, Serialize, Deserialize)]
#[cfg_attr(feature = "native-prototype", derive(uniffi::Record))]
pub struct DiskInfo {
    pub filesystem: String,
    pub path: String,
    pub total: String,
    pub used: String,
    pub available: String,
    pub usage: u32,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct NetworkInterface {
    pub name: String,
    pub rx_bytes: u64,
    pub tx_bytes: u64,
    pub rx_packets: u64,
    pub tx_packets: u64,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct NetworkConnection {
    pub protocol: String,
    pub local_address: String,
    pub remote_address: String,
    pub state: String,
    pub pid_program: String,
}

#[derive(Debug, Serialize, Deserialize)]
#[cfg_attr(feature = "native-prototype", derive(uniffi::Record))]
pub struct NetworkBandwidth {
    pub interface: String,
    pub rx_bytes_per_sec: f64,
    pub tx_bytes_per_sec: f64,
}

#[derive(Debug, Serialize, Deserialize, Clone, PartialEq)]
#[cfg_attr(feature = "native-prototype", derive(uniffi::Enum))]
#[serde(rename_all = "lowercase")]
pub enum GpuVendor {
    Nvidia,
    Amd,
    Unknown,
}

#[derive(Debug, Serialize, Deserialize, Clone)]
#[cfg_attr(feature = "native-prototype", derive(uniffi::Record))]
pub struct GpuInfo {
    pub index: u32,
    pub name: String,
    pub vendor: GpuVendor,
    pub driver_version: Option<String>,
    /// NVIDIA only.
    pub cuda_version: Option<String>,
}

#[derive(Debug, Serialize, Deserialize, Clone)]
#[cfg_attr(feature = "native-prototype", derive(uniffi::Record))]
pub struct GpuStats {
    pub index: u32,
    pub name: String,
    pub vendor: GpuVendor,
    /// GPU core usage %.
    pub utilization: f64,
    /// MiB.
    pub memory_used: u64,
    /// MiB.
    pub memory_total: u64,
    pub memory_percent: f64,
    /// Celsius.
    pub temperature: Option<f64>,
    /// Watts.
    pub power_draw: Option<f64>,
    /// Watts.
    pub power_limit: Option<f64>,
    /// %.
    pub fan_speed: Option<f64>,
    /// NVIDIA NVENC %.
    pub encoder_util: Option<f64>,
    /// NVIDIA NVDEC %.
    pub decoder_util: Option<f64>,
}

#[derive(Debug, Serialize, Deserialize, Clone)]
#[cfg_attr(feature = "native-prototype", derive(uniffi::Record))]
pub struct GpuDetectionResult {
    pub available: bool,
    pub vendor: GpuVendor,
    pub gpus: Vec<GpuInfo>,
    /// "nvidia-smi", "rocm-smi", "sysfs" or "none".
    pub detection_method: String,
}

#[derive(Debug, Serialize, Deserialize, Clone)]
#[cfg_attr(feature = "native-prototype", derive(uniffi::Record))]
pub struct LogSource {
    pub id: String,
    pub name: String,
    /// "file" | "journal" | "docker".
    pub source_type: String,
    pub path: String,
    pub category: String,
    pub size_human: Option<String>,
}

#[derive(Clone, Copy)]
#[cfg_attr(feature = "native-prototype", derive(uniffi::Enum))]
pub enum LogSourceKind {
    File,
    Journal,
    Docker,
}

#[derive(Debug, Clone, Copy, Serialize)]
#[cfg_attr(feature = "native-prototype", derive(uniffi::Enum))]
#[serde(rename_all = "lowercase")]
pub enum LogLevel {
    Error,
    Warn,
    Info,
    Debug,
    Trace,
    Unknown,
}

#[derive(Debug, Serialize)]
#[cfg_attr(feature = "native-prototype", derive(uniffi::Record))]
#[serde(rename_all = "camelCase")]
pub struct LogLine {
    pub line_number: u32,
    pub raw: String,
    pub level: LogLevel,
    pub timestamp: Option<String>,
    pub message: String,
}

#[derive(Debug, Serialize)]
#[cfg_attr(feature = "native-prototype", derive(uniffi::Record))]
pub struct LogSnapshot {
    pub output: String,
    pub lines: Vec<LogLine>,
}

/// CPU, memory and swap, each from its own command. A command that fails
/// contributes zeros rather than failing the whole sample.
pub async fn system_stats(client: &SshClient, os: &OsInfo) -> SystemStats {
    let cpu_percent = client
        .execute_command(os.cpu_cmd())
        .await
        .ok()
        .and_then(|output| output.trim().parse::<f64>().ok())
        .unwrap_or(0.0);
    let memory = memory_pair(&client.execute_command(os.memory_cmd()).await.unwrap_or_default());
    let swap = memory_pair(&client.execute_command(os.swap_cmd()).await.unwrap_or_default());
    SystemStats {
        cpu_percent,
        memory,
        swap,
    }
}

fn memory_pair(output: &str) -> MemoryStats {
    let mut parts = output.split_whitespace();
    MemoryStats {
        total: parts.next().and_then(|value| value.parse().ok()).unwrap_or(0),
        used: parts.next().and_then(|value| value.parse().ok()).unwrap_or(0),
    }
}

/// `sort_by` is `"mem"` or anything else for CPU.
pub async fn processes(client: &SshClient, os: &OsInfo, sort_by: &str) -> Result<Vec<ProcessInfo>> {
    let sort_option = match sort_by {
        "mem" => "mem",
        _ => "cpu",
    };
    let output = client.execute_command(&os.process_cmd(sort_option)).await?;

    let compact = os.family == crate::os_detect::OsFamily::MacOS;
    let command_column = if compact { 4 } else { 10 };
    Ok(output
        .lines()
        .skip(usize::from(!compact))
        .filter_map(|line| {
            let parts: Vec<_> = line.split_whitespace().collect();
            (parts.len() > command_column).then(|| ProcessInfo {
                user: parts[0].to_string(),
                pid: parts[1].to_string(),
                cpu: parts[2].to_string(),
                mem: parts[3].to_string(),
                command: parts[command_column..].join(" "),
            })
        })
        .collect())
}

pub async fn disk_usage(client: &SshClient, os: &OsInfo) -> Result<Vec<DiskInfo>> {
    let output = client.execute_command(os.disk_usage_cmd()).await?;

    let mut disks = Vec::new();
    for line in output.lines() {
        if line.trim().is_empty() {
            continue;
        }
        // filesystem|mountpoint|size|used|avail|use%
        let parts: Vec<&str> = line.split('|').collect();
        if parts.len() == 6 {
            disks.push(DiskInfo {
                filesystem: parts[0].to_string(),
                path: parts[1].to_string(),
                total: parts[2].to_string(),
                used: parts[3].to_string(),
                available: parts[4].to_string(),
                usage: parts[5].trim_end_matches('%').parse::<u32>().unwrap_or(0),
            });
        }
    }
    Ok(disks)
}

pub async fn network_interfaces(client: &SshClient, os: &OsInfo) -> Result<Vec<NetworkInterface>> {
    let output = client.execute_command(os.network_stats_cmd()).await?;

    let mut interfaces = Vec::new();
    for line in output.lines() {
        if line.trim().is_empty() {
            continue;
        }
        let parts: Vec<&str> = line.split(',').collect();
        if parts.len() == 5 {
            if let (Ok(rx_bytes), Ok(tx_bytes), Ok(rx_packets), Ok(tx_packets)) = (
                parts[1].parse::<u64>(),
                parts[2].parse::<u64>(),
                parts[3].parse::<u64>(),
                parts[4].parse::<u64>(),
            ) {
                interfaces.push(NetworkInterface {
                    name: parts[0].to_string(),
                    rx_bytes,
                    tx_bytes,
                    rx_packets,
                    tx_packets,
                });
            }
        }
    }
    Ok(interfaces)
}

pub async fn active_connections(
    client: &SshClient,
    os: &OsInfo,
) -> Result<Vec<NetworkConnection>> {
    let output = client.execute_command(os.active_connections_cmd()).await?;

    let mut connections = Vec::new();
    for line in output.lines() {
        if line.trim().is_empty() {
            continue;
        }
        // Proto Recv-Q Send-Q Local-Address:Port Peer-Address:Port Process
        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts.len() >= 6 {
            let state = if parts[1] != "0" {
                "ESTAB".to_string()
            } else {
                parts[1].to_string()
            };
            connections.push(NetworkConnection {
                protocol: parts[0].to_string(),
                local_address: parts[4].to_string(),
                remote_address: parts[5].to_string(),
                state,
                pid_program: parts.get(6).unwrap_or(&"").to_string(),
            });
        }
    }
    Ok(connections)
}

/// The bandwidth command prints one sample before and one after a pause; the
/// two halves are zipped by interface name.
pub async fn network_bandwidth(client: &SshClient, os: &OsInfo) -> Result<Vec<NetworkBandwidth>> {
    let output = client.execute_command(os.network_bandwidth_cmd()).await?;
    let (before, after) = output
        .split_once("---\n")
        .ok_or_else(|| anyhow::anyhow!("Incomplete network sample"))?;
    let before: HashMap<_, _> = before.lines().filter_map(interface_counters).collect();
    Ok(after
        .lines()
        .filter_map(interface_counters)
        .filter_map(|(name, (rx, tx))| {
            let (old_rx, old_tx) = *before.get(name)?;
            Some(NetworkBandwidth {
                interface: name.to_string(),
                rx_bytes_per_sec: rx.saturating_sub(old_rx) as f64,
                tx_bytes_per_sec: tx.saturating_sub(old_tx) as f64,
            })
        })
        .collect())
}

fn interface_counters(line: &str) -> Option<(&str, (u64, u64))> {
    let mut fields = line.split(',');
    let name = fields.next()?;
    let received = fields.next()?.parse().ok()?;
    let sent = fields.next()?.parse().ok()?;
    Some((name, (received, sent)))
}

/// Round-trip time of one lightweight command, in milliseconds.
pub async fn latency_ms(client: &SshClient) -> Result<f64> {
    let start = std::time::Instant::now();
    let output = client
        .execute_command("echo ping")
        .await
        .map_err(|error| anyhow::anyhow!("SSH connection error: {error}"))?;
    let elapsed = start.elapsed().as_secs_f64() * 1000.0;
    if output.trim() == "ping" {
        Ok(elapsed)
    } else {
        Err(anyhow::anyhow!("Command verification failed"))
    }
}

pub async fn detect_gpu(client: &SshClient) -> GpuDetectionResult {
    // NVIDIA first, as the most common case.
    let nvidia_check = client
        .execute_command("which nvidia-smi 2>/dev/null && nvidia-smi --query-gpu=index,name,driver_version --format=csv,noheader 2>/dev/null")
        .await;

    if let Ok(output) = nvidia_check {
        let output = output.trim();
        if !output.is_empty() && !output.contains("not found") && !output.contains("No such file") {
            let mut gpus = Vec::new();
            for line in output.lines() {
                if line.contains("nvidia-smi") || line.trim().is_empty() {
                    continue;
                }
                let parts: Vec<&str> = line.split(',').map(|s| s.trim()).collect();
                if parts.len() >= 2 {
                    // The CUDA version is only in the nvidia-smi header, not in
                    // the query output.
                    let cuda_version = client
                        .execute_command("nvidia-smi | sed -n 's/.*CUDA Version: \\([0-9.]*\\).*/\\1/p' | head -1")
                        .await
                        .ok()
                        .map(|output| output.trim().to_string())
                        .filter(|version| !version.is_empty());

                    gpus.push(GpuInfo {
                        index: parts[0].parse::<u32>().unwrap_or(0),
                        name: parts[1].to_string(),
                        vendor: GpuVendor::Nvidia,
                        driver_version: parts.get(2).map(|version| version.to_string()),
                        cuda_version,
                    });
                }
            }

            if !gpus.is_empty() {
                return GpuDetectionResult {
                    available: true,
                    vendor: GpuVendor::Nvidia,
                    gpus,
                    detection_method: "nvidia-smi".to_string(),
                };
            }
        }
    }

    let amd_rocm_check = client
        .execute_command(
            "which rocm-smi 2>/dev/null && rocm-smi --showid --showproductname 2>/dev/null",
        )
        .await;

    if let Ok(output) = amd_rocm_check {
        let output = output.trim();
        if !output.is_empty() && !output.contains("not found") && output.contains("GPU") {
            let mut current_index = 0u32;
            let mut current_name = String::new();

            for line in output.lines() {
                if line.contains("rocm-smi") || line.trim().is_empty() || line.starts_with('=') {
                    continue;
                }
                if line.contains("GPU[") {
                    if let Some(start) = line.find("GPU[") {
                        if let Some(end) = line[start..].find(']') {
                            current_index = line[start + 4..start + end]
                                .parse::<u32>()
                                .unwrap_or(current_index);
                        }
                    }
                }
                if line.contains("Card series:") || line.contains("Card model:") {
                    if let Some(name) = line.split(':').nth(1) {
                        current_name = name.trim().to_string();
                    }
                }
            }

            if current_name.is_empty() {
                current_name = "AMD GPU".to_string();
            }

            return GpuDetectionResult {
                available: true,
                vendor: GpuVendor::Amd,
                gpus: vec![GpuInfo {
                    index: current_index,
                    name: current_name,
                    vendor: GpuVendor::Amd,
                    driver_version: None,
                    cuda_version: None,
                }],
                detection_method: "rocm-smi".to_string(),
            };
        }
    }

    let amd_sysfs_check = client
        .execute_command("ls /sys/class/drm/card*/device/gpu_busy_percent 2>/dev/null | head -1")
        .await;

    if let Ok(output) = amd_sysfs_check {
        let output = output.trim();
        if !output.is_empty() && output.contains("gpu_busy_percent") {
            let card_count = client
                .execute_command(
                    "ls -d /sys/class/drm/card[0-9]*/device/gpu_busy_percent 2>/dev/null | wc -l",
                )
                .await
                .ok()
                .and_then(|output| output.trim().parse::<u32>().ok())
                .unwrap_or(1);

            return GpuDetectionResult {
                available: true,
                vendor: GpuVendor::Amd,
                gpus: (0..card_count)
                    .map(|index| GpuInfo {
                        index,
                        name: format!("AMD GPU {index}"),
                        vendor: GpuVendor::Amd,
                        driver_version: None,
                        cuda_version: None,
                    })
                    .collect(),
                detection_method: "sysfs".to_string(),
            };
        }
    }

    GpuDetectionResult {
        available: false,
        vendor: GpuVendor::Unknown,
        gpus: Vec::new(),
        detection_method: "none".to_string(),
    }
}

pub async fn gpu_stats(client: &SshClient) -> Result<Vec<GpuStats>> {
    let nvidia_cmd = "nvidia-smi --query-gpu=index,name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw,power.limit,fan.speed,utilization.encoder,utilization.decoder --format=csv,noheader,nounits 2>/dev/null";

    if let Ok(output) = client.execute_command(nvidia_cmd).await {
        let output = output.trim();
        if !output.is_empty() && !output.contains("not found") && !output.contains("Failed") {
            let mut gpus = Vec::new();
            for line in output.lines() {
                if line.trim().is_empty() {
                    continue;
                }
                let parts: Vec<&str> = line.split(',').map(|s| s.trim()).collect();
                if parts.len() >= 5 {
                    let memory_used = parts[3].parse::<u64>().unwrap_or(0);
                    let memory_total = parts[4].parse::<u64>().unwrap_or(1);
                    gpus.push(GpuStats {
                        index: parts[0].parse::<u32>().unwrap_or(0),
                        name: parts[1].to_string(),
                        vendor: GpuVendor::Nvidia,
                        utilization: parts[2].parse::<f64>().unwrap_or(0.0),
                        memory_used,
                        memory_total,
                        memory_percent: memory_percent(memory_used, memory_total),
                        temperature: parts.get(5).and_then(|value| value.parse::<f64>().ok()),
                        power_draw: parts.get(6).and_then(|value| value.parse::<f64>().ok()),
                        power_limit: parts.get(7).and_then(|value| value.parse::<f64>().ok()),
                        fan_speed: parts.get(8).and_then(|value| value.parse::<f64>().ok()),
                        encoder_util: parts.get(9).and_then(|value| value.parse::<f64>().ok()),
                        decoder_util: parts.get(10).and_then(|value| value.parse::<f64>().ok()),
                    });
                }
            }
            if !gpus.is_empty() {
                return Ok(gpus);
            }
        }
    }

    let amd_rocm_cmd =
        "rocm-smi --showuse --showmeminfo vram --showtemp --showpower --showfan --json 2>/dev/null";

    if let Ok(output) = client.execute_command(amd_rocm_cmd).await {
        let output = output.trim();
        if !output.is_empty() && output.starts_with('{') {
            if let Ok(json) = serde_json::from_str::<serde_json::Value>(output) {
                let mut gpus = Vec::new();
                if let Some(object) = json.as_object() {
                    for (key, value) in object {
                        if !key.starts_with("card") {
                            continue;
                        }
                        let index = key.trim_start_matches("card").parse::<u32>().unwrap_or(0);
                        let memory_used = json_number(value, "VRAM Total Used Memory (B)")
                            .map(|bytes| bytes as u64 / (1024 * 1024))
                            .unwrap_or(0);
                        let memory_total = json_number(value, "VRAM Total Memory (B)")
                            .map(|bytes| bytes as u64 / (1024 * 1024))
                            .unwrap_or(1);
                        gpus.push(GpuStats {
                            index,
                            name: format!("AMD GPU {index}"),
                            vendor: GpuVendor::Amd,
                            utilization: json_number(value, "GPU use (%)").unwrap_or(0.0),
                            memory_used,
                            memory_total,
                            memory_percent: memory_percent(memory_used, memory_total),
                            temperature: json_number(value, "Temperature (Sensor edge) (C)"),
                            power_draw: json_number(value, "Average Graphics Package Power (W)"),
                            power_limit: None,
                            fan_speed: json_number(value, "Fan speed (%)"),
                            encoder_util: None,
                            decoder_util: None,
                        });
                    }
                }
                if !gpus.is_empty() {
                    return Ok(gpus);
                }
            }
        }
    }

    let amd_sysfs_cmd = r#"
for card in /sys/class/drm/card[0-9]*; do
    if [ -f "$card/device/gpu_busy_percent" ]; then
        idx=$(basename $card | sed 's/card//')
        util=$(cat "$card/device/gpu_busy_percent" 2>/dev/null || echo "0")
        vram_used=$(cat "$card/device/mem_info_vram_used" 2>/dev/null || echo "0")
        vram_total=$(cat "$card/device/mem_info_vram_total" 2>/dev/null || echo "0")
        hwmon=$(ls -d "$card/device/hwmon/hwmon"* 2>/dev/null | head -1)
        if [ -n "$hwmon" ]; then
            temp=$(cat "$hwmon/temp1_input" 2>/dev/null || echo "0")
            power=$(cat "$hwmon/power1_average" 2>/dev/null || echo "0")
            fan=$(cat "$hwmon/fan1_input" 2>/dev/null || echo "0")
            fan_max=$(cat "$hwmon/fan1_max" 2>/dev/null || echo "1")
        else
            temp="0"
            power="0"
            fan="0"
            fan_max="1"
        fi
        echo "$idx|$util|$vram_used|$vram_total|$temp|$power|$fan|$fan_max"
    fi
done
"#;

    if let Ok(output) = client.execute_command(amd_sysfs_cmd).await {
        let output = output.trim();
        if !output.is_empty() {
            let mut gpus = Vec::new();
            for line in output.lines() {
                if line.trim().is_empty() {
                    continue;
                }
                let parts: Vec<&str> = line.split('|').collect();
                if parts.len() >= 8 {
                    let index = parts[0].parse::<u32>().unwrap_or(0);
                    let memory_used = parts[2].parse::<u64>().unwrap_or(0) / (1024 * 1024);
                    let memory_total = parts[3].parse::<u64>().unwrap_or(1) / (1024 * 1024);
                    gpus.push(GpuStats {
                        index,
                        name: format!("AMD GPU {index}"),
                        vendor: GpuVendor::Amd,
                        utilization: parts[1].parse::<f64>().unwrap_or(0.0),
                        memory_used,
                        memory_total,
                        memory_percent: memory_percent(memory_used, memory_total),
                        // Millidegrees.
                        temperature: parts[4].parse::<f64>().ok().map(|value| value / 1000.0),
                        // Microwatts.
                        power_draw: parts[5].parse::<f64>().ok().map(|value| value / 1_000_000.0),
                        power_limit: None,
                        fan_speed: match (parts[6].parse::<f64>(), parts[7].parse::<f64>()) {
                            (Ok(fan), Ok(max)) if max > 0.0 => Some((fan / max) * 100.0),
                            _ => None,
                        },
                        encoder_util: None,
                        decoder_util: None,
                    });
                }
            }
            if !gpus.is_empty() {
                return Ok(gpus);
            }
        }
    }

    Err(anyhow::anyhow!(
        "No GPU detected or drivers not installed"
    ))
}

fn memory_percent(used: u64, total: u64) -> f64 {
    if total > 0 {
        (used as f64 / total as f64) * 100.0
    } else {
        0.0
    }
}

/// rocm-smi prints every value as a string, some with a trailing `%`.
fn json_number(value: &serde_json::Value, key: &str) -> Option<f64> {
    value
        .get(key)
        .and_then(|value| value.as_str())
        .and_then(|text| text.trim_end_matches('%').parse::<f64>().ok())
}

fn categorize_log_file(name: &str) -> String {
    let lower = name.to_lowercase();
    if lower.contains("auth") || lower.contains("secure") || lower.contains("faillog") {
        "auth".into()
    } else if lower.contains("kern") || lower.contains("dmesg") {
        "kernel".into()
    } else if lower.contains("syslog") || lower.contains("messages") || lower.contains("boot") {
        "system".into()
    } else if lower.contains("cron") {
        "cron".into()
    } else if lower.contains("mail") {
        "mail".into()
    } else if lower.contains("dpkg") || lower.contains("yum") || lower.contains("apt") {
        "package".into()
    } else if lower.contains("nginx") || lower.contains("apache") || lower.contains("httpd") {
        "web".into()
    } else {
        "application".into()
    }
}

/// Files under `/var/log`, running `systemctl` units and Docker containers,
/// sorted files-first by category then name. A probe that fails contributes
/// nothing rather than failing the whole discovery.
pub async fn log_sources(client: &SshClient) -> Vec<LogSource> {
    let mut sources: Vec<LogSource> = Vec::new();

    let file_cmd = concat!(
        "find /var/log -maxdepth 3 -type f \\( ",
        "-name '*.log' -o -name '*.log.*' -o ",
        "-name 'syslog' -o -name 'syslog.*' -o ",
        "-name 'messages' -o -name 'messages.*' -o ",
        "-name 'auth.log' -o -name 'auth.log.*' -o ",
        "-name 'secure' -o -name 'secure.*' -o ",
        "-name 'kern.log' -o -name 'daemon.log' -o ",
        "-name 'dmesg' -o -name 'mail.log' -o ",
        "-name 'cron' -o -name 'cron.log' -o ",
        "-name 'boot.log' -o -name 'dpkg.log' -o ",
        "-name 'yum.log' -o -name 'alternatives.log' ",
        "\\) -exec sh -c 'for path do if [ -r \"$path\" ]; then printf \"%s\\n\" \"$path\"; fi; done' sh {} + 2>/dev/null | head -80"
    );

    if let Ok(output) = client.execute_command(file_cmd).await {
        for line in output.lines() {
            let path = line.to_string();
            if path.is_empty() {
                continue;
            }
            let name = path.rsplit('/').next().unwrap_or(&path).to_string();
            let category = categorize_log_file(&name);
            sources.push(LogSource {
                id: format!("file:{path}"),
                name,
                source_type: "file".into(),
                path,
                category,
                size_human: None,
            });
        }
    }

    if !sources.is_empty() {
        let file_paths: Vec<String> = sources
            .iter()
            .filter(|source| source.source_type == "file")
            .map(|source| shell_quote(&source.path))
            .collect();

        let size_cmd = format!("du -h {} 2>/dev/null", file_paths.join(" "));
        if let Ok(output) = client.execute_command(&size_cmd).await {
            for line in output.lines() {
                if let Some((size, path)) = line.split_once('\t') {
                    if let Some(source) = sources.iter_mut().find(|source| source.path == path) {
                        source.size_human = Some(size.trim().to_string());
                    }
                }
            }
        }
    }

    let journal_cmd = "systemctl list-units --type=service --state=running --no-pager --no-legend 2>/dev/null | awk '{print $1}' | head -30";
    if let Ok(output) = client.execute_command(journal_cmd).await {
        for line in output.lines() {
            let unit = line.trim().to_string();
            if unit.is_empty() || unit.starts_with("UNIT") {
                continue;
            }
            let name = unit.strip_suffix(".service").unwrap_or(&unit).to_string();
            sources.push(LogSource {
                id: format!("journal:{unit}"),
                name,
                source_type: "journal".into(),
                path: unit,
                category: "service".to_string(),
                size_human: None,
            });
        }
    }

    let docker_cmd = "docker ps --format '{{.Names}}\t{{.Status}}' 2>/dev/null | head -20";
    if let Ok(output) = client.execute_command(docker_cmd).await {
        if !output.contains("command not found") && !output.contains("Cannot connect") {
            for line in output.lines() {
                let parts: Vec<&str> = line.trim().splitn(2, '\t').collect();
                if parts.is_empty() || parts[0].is_empty() {
                    continue;
                }
                let container = parts[0].to_string();
                let status = parts.get(1).map(|status| status.to_string());
                sources.push(LogSource {
                    id: format!("docker:{container}"),
                    name: container.clone(),
                    source_type: "docker".into(),
                    path: container,
                    category: "container".to_string(),
                    size_human: status,
                });
            }
        }
    }

    sources.sort_by(|a, b| {
        let type_order = |source_type: &str| match source_type {
            "file" => 0,
            "journal" => 1,
            "docker" => 2,
            _ => 3,
        };
        type_order(&a.source_type)
            .cmp(&type_order(&b.source_type))
            .then(a.category.cmp(&b.category))
            .then(a.name.cmp(&b.name))
    });

    sources
}

/// Read a bounded tail through the existing authenticated SSH transport.
pub async fn read_log(
    client: &SshClient,
    kind: LogSourceKind,
    path: &str,
    line_count: u32,
) -> Result<LogSnapshot> {
    if path.is_empty() || path.contains('\0') {
        anyhow::bail!("Enter a log path or choose a log source.");
    }
    let handle = client
        .session_handle()
        .ok_or_else(|| anyhow::anyhow!("The SSH session is closed."))?;
    let path = shell_quote(path);
    let count = line_count.clamp(1, 1000);
    let command = match kind {
        LogSourceKind::File => format!("tail -n {count} < {path}"),
        LogSourceKind::Journal => format!("journalctl --unit={path} --lines={count} --no-pager"),
        LogSourceKind::Docker => format!("docker logs --tail {count} -- {path} 2>&1"),
    };
    let capture = crate::ssh::exec_capture_with_limit(
        &handle,
        &command,
        Duration::from_secs(8),
        Some(1024 * 1024),
    )
    .await?;
    if !matches!(capture.exit_code, Some(0))
        && (capture.exit_code.is_some() || capture.stdout.is_empty())
    {
        let detail = if capture.stderr.trim().is_empty() {
            capture.stdout.trim()
        } else {
            capture.stderr.trim()
        };
        let detail: String = detail.chars().take(500).collect();
        if detail.is_empty() {
            anyhow::bail!("The remote log could not be read.");
        }
        anyhow::bail!("{detail}");
    }
    Ok(LogSnapshot {
        lines: parse_log_lines(&capture.stdout),
        output: capture.stdout,
    })
}

fn parse_log_lines(output: &str) -> Vec<LogLine> {
    static LEVELS: LazyLock<[(Regex, LogLevel); 5]> = LazyLock::new(|| {
        [
            (
                r"(?i)\b(error|err|fatal|crit(?:ical)?|panic|exception|fail(?:ed|ure)?)\b",
                LogLevel::Error,
            ),
            (r"(?i)\bwarn(?:ing)?\b", LogLevel::Warn),
            (r"(?i)\b(info|notice)\b", LogLevel::Info),
            (r"(?i)\b(debug|dbg)\b", LogLevel::Debug),
            (r"(?i)\b(trace|verbose)\b", LogLevel::Trace),
        ]
        .map(|(pattern, level)| (Regex::new(pattern).unwrap(), level))
    });
    static TIMESTAMP: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(concat!(
            r"^(?:(\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?)\s+|",
            r"([A-Z][a-z]{2}\s+\d{1,2}\s+\d{2}:\d{2}:\d{2})\s+|",
            r"\[(\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?)\]\s*|",
            r"(\d{2}:\d{2}:\d{2}(?:\.\d+)?)\s+)",
        ))
        .unwrap()
    });

    output
        .lines()
        .filter(|line| !line.trim().is_empty())
        .enumerate()
        .map(|(index, raw)| {
            let level = LEVELS
                .iter()
                .find(|(matcher, _)| matcher.is_match(raw))
                .map(|(_, level)| *level)
                .unwrap_or(LogLevel::Unknown);
            let (timestamp, message) = match TIMESTAMP.captures(raw) {
                Some(captures) => {
                    let prefix = captures.get(0).unwrap();
                    let time = captures
                        .iter()
                        .skip(1)
                        .flatten()
                        .next()
                        .map(|time| time.as_str().to_string());
                    (time, &raw[prefix.end()..])
                }
                None => (None, raw),
            };
            LogLine {
                line_number: index as u32 + 1,
                raw: raw.to_string(),
                level,
                timestamp,
                message: message.to_string(),
            }
        })
        .collect()
}
