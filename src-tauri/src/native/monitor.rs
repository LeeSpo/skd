use crate::monitoring::{
    self, DiskInfo, GpuDetectionResult, GpuStats, LogSnapshot, LogSource, LogSourceKind,
    NetworkBandwidth, SystemStats,
};
use crate::native_ssh::{NativeSshError, NativeSshSession};
use crate::ssh::SshClient;
use std::time::Duration;

const COMMAND_TIMEOUT: Duration = Duration::from_secs(5);
const TOP_PROCESSES: usize = 8;

#[derive(uniffi::Enum)]
pub enum MonitorProcessSort {
    Cpu,
    Memory,
}

#[derive(uniffi::Record)]
pub struct MonitorProcess {
    pub pid: u32,
    pub user: String,
    pub cpu_percent: f64,
    pub memory_percent: f64,
    pub command: String,
}

#[uniffi::export(async_runtime = "tokio")]
impl NativeSshSession {
    pub async fn monitor_overview(&self) -> Result<SystemStats, NativeSshError> {
        let client = self.monitor_client()?;
        let os = self.cached_os_info(&client).await;
        Ok(monitoring::system_stats(&client, &os).await)
    }

    pub async fn monitor_processes(
        &self,
        sort: MonitorProcessSort,
    ) -> Result<Vec<MonitorProcess>, NativeSshError> {
        let client = self.monitor_client()?;
        let os = self.cached_os_info(&client).await;
        let sort = match sort {
            MonitorProcessSort::Cpu => "cpu",
            MonitorProcessSort::Memory => "mem",
        };
        let processes = monitoring::processes(&client, &os, sort)
            .await
            .map_err(NativeSshError::failed)?;
        Ok(processes
            .into_iter()
            .filter_map(|process| {
                Some(MonitorProcess {
                    pid: process.pid.parse().ok()?,
                    user: process.user,
                    cpu_percent: process.cpu.parse().ok()?,
                    memory_percent: process.mem.parse().ok()?,
                    command: process.command,
                })
            })
            .take(TOP_PROCESSES)
            .collect())
    }

    pub async fn monitor_disks(&self) -> Result<Vec<DiskInfo>, NativeSshError> {
        let client = self.monitor_client()?;
        let os = self.cached_os_info(&client).await;
        monitoring::disk_usage(&client, &os)
            .await
            .map_err(NativeSshError::failed)
    }

    pub async fn monitor_detect_gpu(&self) -> Result<GpuDetectionResult, NativeSshError> {
        let client = self.monitor_client()?;
        Ok(self
            .monitor_gpu
            .get_or_init(|| monitoring::detect_gpu(&client))
            .await
            .clone())
    }

    pub async fn monitor_gpu_stats(&self) -> Result<Vec<GpuStats>, NativeSshError> {
        monitoring::gpu_stats(&self.monitor_client()?)
            .await
            .map_err(NativeSshError::failed)
    }

    pub async fn monitor_bandwidth(&self) -> Result<Vec<NetworkBandwidth>, NativeSshError> {
        let client = self.monitor_client()?;
        let os = self.cached_os_info(&client).await;
        monitoring::network_bandwidth(&client, &os)
            .await
            .map_err(NativeSshError::failed)
    }

    pub async fn monitor_latency(&self) -> Result<f64, NativeSshError> {
        monitoring::latency_ms(&self.monitor_client()?)
            .await
            .map_err(NativeSshError::failed)
    }

    pub async fn monitor_log_sources(&self) -> Result<Vec<LogSource>, NativeSshError> {
        Ok(monitoring::log_sources(&self.monitor_client()?).await)
    }

    pub async fn monitor_read_log(
        &self,
        kind: LogSourceKind,
        path: String,
        lines: u32,
    ) -> Result<LogSnapshot, NativeSshError> {
        monitoring::read_log(&self.monitor_client()?, kind, &path, lines)
            .await
            .map_err(NativeSshError::failed)
    }
}

impl NativeSshSession {
    fn monitor_client(&self) -> Result<SshClient, NativeSshError> {
        self.client()
            .map(|client| client.with_command_timeout(COMMAND_TIMEOUT))
            .ok_or(NativeSshError::Closed)
    }
}
