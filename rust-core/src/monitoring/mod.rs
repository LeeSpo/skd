//! Remote monitoring and log parsing over SSH.

mod gpu;
mod logs;

pub use gpu::{detect_gpu, gpu_stats};
pub use logs::{log_sources, read_log};

use crate::os_detect::OsInfo;
use crate::ssh::SshClient;
use anyhow::Result;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;

#[derive(Debug, Serialize, Deserialize, uniffi::Record)]
pub struct MemoryStats {
    pub total: u64,
    pub used: u64,
}

#[derive(Debug, Serialize, Deserialize, uniffi::Record)]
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

#[derive(Debug, Serialize, Deserialize, uniffi::Record)]
pub struct DiskInfo {
    pub filesystem: String,
    pub path: String,
    pub total: String,
    pub used: String,
    pub available: String,
    pub usage: u32,
}

#[derive(Debug, Serialize, Deserialize, uniffi::Record)]
pub struct NetworkBandwidth {
    pub interface: String,
    pub rx_bytes_per_sec: f64,
    pub tx_bytes_per_sec: f64,
}

#[derive(Debug, Serialize, Deserialize, Clone, PartialEq, uniffi::Enum)]
#[serde(rename_all = "lowercase")]
pub enum GpuVendor {
    Nvidia,
    Amd,
    Unknown,
}

#[derive(Debug, Serialize, Deserialize, Clone, uniffi::Record)]
pub struct GpuInfo {
    pub index: u32,
    pub name: String,
    pub vendor: GpuVendor,
    pub driver_version: Option<String>,
    /// NVIDIA only.
    pub cuda_version: Option<String>,
}

#[derive(Debug, Serialize, Deserialize, Clone, uniffi::Record)]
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

#[derive(Debug, Serialize, Deserialize, Clone, uniffi::Record)]
pub struct GpuDetectionResult {
    pub available: bool,
    pub vendor: GpuVendor,
    pub gpus: Vec<GpuInfo>,
    /// "nvidia-smi", "rocm-smi", "sysfs" or "none".
    pub detection_method: String,
}

#[derive(Debug, Serialize, Deserialize, Clone, uniffi::Record)]
pub struct LogSource {
    pub id: String,
    pub name: String,
    /// "file" | "journal" | "docker".
    pub source_type: String,
    pub path: String,
    pub category: String,
    pub size_human: Option<String>,
}

#[derive(Clone, Copy, uniffi::Enum)]
pub enum LogSourceKind {
    File,
    Journal,
    Docker,
}

#[derive(Debug, Clone, Copy, Serialize, uniffi::Enum)]
#[serde(rename_all = "lowercase")]
pub enum LogLevel {
    Error,
    Warn,
    Info,
    Debug,
    Trace,
    Unknown,
}

#[derive(Debug, Serialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct LogLine {
    pub line_number: u32,
    pub raw: String,
    pub level: LogLevel,
    pub timestamp: Option<String>,
    pub message: String,
}

#[derive(Debug, Serialize, uniffi::Record)]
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
    let memory = memory_pair(
        &client
            .execute_command(os.memory_cmd())
            .await
            .unwrap_or_default(),
    );
    let swap = memory_pair(
        &client
            .execute_command(os.swap_cmd())
            .await
            .unwrap_or_default(),
    );
    SystemStats {
        cpu_percent,
        memory,
        swap,
    }
}

fn memory_pair(output: &str) -> MemoryStats {
    let mut parts = output.split_whitespace();
    MemoryStats {
        total: parts
            .next()
            .and_then(|value| value.parse().ok())
            .unwrap_or(0),
        used: parts
            .next()
            .and_then(|value| value.parse().ok())
            .unwrap_or(0),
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
