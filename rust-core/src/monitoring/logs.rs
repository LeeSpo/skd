use super::{LogLevel, LogLine, LogSnapshot, LogSource, LogSourceKind};
use crate::shell_integration::shell_quote;
use crate::ssh::SshClient;
use anyhow::Result;
use regex::Regex;
use std::sync::LazyLock;
use std::time::Duration;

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
