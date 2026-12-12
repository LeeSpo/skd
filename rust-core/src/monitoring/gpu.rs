use super::{json_number, memory_percent, GpuDetectionResult, GpuInfo, GpuStats, GpuVendor};
use crate::ssh::SshClient;
use anyhow::Result;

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
                        power_draw: parts[5]
                            .parse::<f64>()
                            .ok()
                            .map(|value| value / 1_000_000.0),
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

    Err(anyhow::anyhow!("No GPU detected or drivers not installed"))
}
