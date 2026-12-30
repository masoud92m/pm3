use crate::daemon::{ensure_daemon_running, is_daemon_running, rpc_call};
use crate::model::{format_bytes, RpcRequest, RpcResponse};
use crate::paths::{now_epoch_ms, PmPaths};
use flate2::read::{DeflateDecoder, GzDecoder};
use serde_json::Value;
use std::cmp::Ordering;
use std::env;
use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::net::TcpStream;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;

const DEFAULT_GITHUB_REPO: &str = "masoud92m/pm3";

#[derive(Debug, Clone, Default)]
pub struct SelfUpdateOptions {
    pub check_only: bool,
    pub force: bool,
    pub target_tag: Option<String>,
}

struct PlatformAsset {
    target_triple: &'static str,
    archive_name: &'static str,
    checksums_name: &'static str,
    binary_name: &'static str,
    is_zip: bool,
}

pub fn run_self_update(paths: &PmPaths, opts: SelfUpdateOptions) -> Result<(), String> {
    let current_ver = env!("CARGO_PKG_VERSION");
    let asset = detect_platform_asset()?;
    let repo = env::var("PM3_GITHUB_REPO")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| DEFAULT_GITHUB_REPO.to_string());

    println!(
        "[PM3] Checking GitHub ({repo}) for updates (current: v{current_ver}, target: {})...",
        asset.target_triple
    );

    let tag = match opts.target_tag {
        Some(ref t) if !t.trim().is_empty() => normalize_tag(t),
        _ => resolve_latest_release_tag(&repo)?,
    };
    let latest_ver = tag.trim_start_matches(['v', 'V']);

    let cmp = compare_semver(current_ver, latest_ver);
    if cmp != Ordering::Less && !opts.force && opts.target_tag.is_none() {
        println!("[PM3] Already up to date (v{current_ver}). Pass `--force` to reinstall.");
        return Ok(());
    }

    if opts.check_only {
        if cmp == Ordering::Less {
            println!(
                "[PM3] Update available: v{current_ver} -> v{latest_ver} ({tag})\nRun `pm3 self-update` to download and install."
            );
        } else {
            println!("[PM3] Version v{current_ver} is up to date (latest: v{latest_ver}).");
        }
        return Ok(());
    }

    let dl_base = release_download_base_url(&repo, &tag);
    let archive_url = format!("{dl_base}/{}", asset.archive_name);
    let sums_url = format!("{dl_base}/{}", asset.checksums_name);

    println!(
        "[PM3] Downloading {} ({tag})...",
        asset.archive_name
    );
    let archive_bytes = http_get_bytes(&archive_url)?;
    if archive_bytes.len() < 1024 {
        return Err(format!(
            "Downloaded archive from {archive_url} is unexpectedly small ({} bytes)",
            archive_bytes.len()
        ));
    }

    // Verify SHA-256 checksum against release SHA256SUMS-<os>.txt (or <archive>.sha256 fallback)
    let actual_sha256 = sha256_hex(&archive_bytes);
    let sums_raw = http_get_bytes(&sums_url)
        .or_else(|_| http_get_bytes(&format!("{archive_url}.sha256")))
        .ok();
    if let Some(raw_bytes) = sums_raw {
        let sums_text = String::from_utf8_lossy(&raw_bytes);
        if let Some(expected) = find_expected_sha256(&sums_text, asset.archive_name) {
            if !expected.eq_ignore_ascii_case(&actual_sha256) {
                return Err(format!(
                    "SHA-256 checksum mismatch for {}!\n  expected: {expected}\n  actual  : {actual_sha256}",
                    asset.archive_name
                ));
            }
            println!("[PM3] Verified SHA-256 checksum ({}).", &actual_sha256[..16]);
        }
    }

    let new_bin_bytes = if asset.is_zip {
        extract_binary_from_zip(&archive_bytes, asset.binary_name)?
    } else {
        extract_binary_from_tar_gz(&archive_bytes, asset.binary_name)?
    };
    validate_extracted_binary(&new_bin_bytes, asset.is_zip)?;

    let current_exe = resolve_target_executable()?;
    println!(
        "[PM3] Extracted {} ({}) -> updating {}...",
        asset.binary_name,
        format_bytes(new_bin_bytes.len() as u64),
        current_exe.display()
    );

    // Preserve active daemon state before stopping daemon (especially important on Windows where daemon locks pm3.exe)
    let daemon_was_running = is_daemon_running(paths);
    let mut snapshot_file: Option<PathBuf> = None;
    if daemon_was_running {
        let snap_name = format!("self-update-{}", now_epoch_ms());
        if let Ok(RpcResponse::Ok { .. }) = rpc_call(
            paths,
            &RpcRequest::Save {
                snapshot: Some(snap_name.clone()),
                force: true,
            },
            false,
        ) {
            let candidate = paths.backups_dir.join(format!("{snap_name}.dump.pm2"));
            if candidate.is_file() {
                snapshot_file = Some(candidate);
            }
        }
        let _ = rpc_call(paths, &RpcRequest::KillDaemon, false);
        // Wait briefly for daemon process to exit and release binary image handle
        std::thread::sleep(Duration::from_millis(120));
    }

    replace_executable(&current_exe, &new_bin_bytes, paths)?;

    if daemon_was_running {
        println!("[PM3] Reloading PM3 daemon with updated binary...");
        reload_daemon_after_update(&current_exe, paths, snapshot_file.as_deref());
    }
    if let Some(sf) = snapshot_file {
        let _ = fs::remove_file(sf);
    }

    println!(
        "[PM3] Successfully updated PM3: v{current_ver} -> v{latest_ver}!"
    );
    Ok(())
}

/// Best-effort cleanup on Windows startup for `<exe>.old` left behind by a previous self-update.
#[cfg(windows)]
pub fn cleanup_old_windows_exe() {
    if let Ok(exe) = env::current_exe() {
        let old = old_exe_backup_path(&exe);
        if old.is_file() {
            let _ = fs::remove_file(old);
        }
    }
}

#[cfg(windows)]
fn old_exe_backup_path(exe: &Path) -> PathBuf {
    let fname = exe
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("pm3.exe");
    exe.with_file_name(format!("{fname}.old"))
}

fn resolve_target_executable() -> Result<PathBuf, String> {
    if let Ok(override_path) = env::var("PM3_SELF_UPDATE_TARGET") {
        if !override_path.trim().is_empty() {
            return Ok(PathBuf::from(override_path));
        }
    }
    let exe = env::current_exe().map_err(|e| format!("Cannot resolve current pm3 path: {e}"))?;
    // On Linux, `/proc/self/exe` canonicalize resolves symlinks cleanly unless deleted
    #[cfg(unix)]
    {
        if let Ok(canon) = fs::canonicalize(&exe) {
            return Ok(canon);
        }
    }
    Ok(exe)
}

fn detect_platform_asset() -> Result<PlatformAsset, String> {
    let os = env::consts::OS;
    let arch = env::consts::ARCH;
    match (os, arch) {
        ("linux", "x86_64") => Ok(PlatformAsset {
            target_triple: "x86_64-unknown-linux-musl",
            archive_name: "pm3-x86_64-unknown-linux-musl.tar.gz",
            checksums_name: "SHA256SUMS-linux.txt",
            binary_name: "pm3",
            is_zip: false,
        }),
        ("linux", "aarch64") => Ok(PlatformAsset {
            target_triple: "aarch64-unknown-linux-musl",
            archive_name: "pm3-aarch64-unknown-linux-musl.tar.gz",
            checksums_name: "SHA256SUMS-linux.txt",
            binary_name: "pm3",
            is_zip: false,
        }),
        ("macos", "aarch64") => Ok(PlatformAsset {
            target_triple: "aarch64-apple-darwin",
            archive_name: "pm3-aarch64-apple-darwin.tar.gz",
            checksums_name: "SHA256SUMS-macos.txt",
            binary_name: "pm3",
            is_zip: false,
        }),
        ("macos", "x86_64") => Ok(PlatformAsset {
            target_triple: "x86_64-apple-darwin",
            archive_name: "pm3-x86_64-apple-darwin.tar.gz",
            checksums_name: "SHA256SUMS-macos.txt",
            binary_name: "pm3",
            is_zip: false,
        }),
        ("windows", "x86_64") => Ok(PlatformAsset {
            target_triple: "x86_64-pc-windows-msvc",
            archive_name: "pm3-x86_64-pc-windows-msvc.zip",
            checksums_name: "SHA256SUMS-windows.txt",
            binary_name: "pm3.exe",
            is_zip: true,
        }),
        ("windows", "aarch64") => Ok(PlatformAsset {
            target_triple: "aarch64-pc-windows-msvc",
            archive_name: "pm3-aarch64-pc-windows-msvc.zip",
            checksums_name: "SHA256SUMS-windows.txt",
            binary_name: "pm3.exe",
            is_zip: true,
        }),
        _ => Err(format!(
            "Prebuilt binary self-update is not available for {os}/{arch}; update from source with `cargo install --path .`"
        )),
    }
}

fn normalize_tag(raw: &str) -> String {
    let t = raw.trim();
    if t.starts_with('v') || t.starts_with('V') {
        format!("v{}", &t[1..])
    } else {
        format!("v{t}")
    }
}

fn release_download_base_url(repo: &str, tag: &str) -> String {
    if let Ok(base) = env::var("PM3_UPDATE_BASE_URL") {
        let trimmed = base.trim().trim_end_matches('/');
        if !trimmed.is_empty() {
            return format!("{trimmed}/download/{tag}");
        }
    }
    format!("https://github.com/{repo}/releases/download/{tag}")
}

fn resolve_latest_release_tag(repo: &str) -> Result<String, String> {
    if let Ok(base) = env::var("PM3_UPDATE_BASE_URL") {
        let trimmed = base.trim().trim_end_matches('/');
        if !trimmed.is_empty() {
            let raw = http_get_bytes(&format!("{trimmed}/latest"))?;
            let val: Value = serde_json::from_slice(&raw)
                .map_err(|e| format!("Invalid release metadata JSON: {e}"))?;
            let tag = val
                .get("tag_name")
                .and_then(Value::as_str)
                .ok_or_else(|| "Missing tag_name in release JSON".to_string())?;
            return Ok(normalize_tag(tag));
        }
    }

    // 1. Try GitHub Releases REST API
    let api_url = format!("https://api.github.com/repos/{repo}/releases/latest");
    if let Ok(raw) = http_get_bytes(&api_url) {
        if let Ok(val) = serde_json::from_slice::<Value>(&raw) {
            if let Some(tag) = val.get("tag_name").and_then(Value::as_str) {
                if !tag.trim().is_empty() {
                    return Ok(normalize_tag(tag));
                }
            }
        }
    }

    // 2. Rate-limit-immune fallback: follow `https://github.com/<repo>/releases/latest` redirect -> `.../releases/tag/vX.Y.Z`
    let web_url = format!("https://github.com/{repo}/releases/latest");
    if let Some(final_url) = resolve_redirect_url(&web_url) {
        if let Some((_, tag_part)) = final_url.rsplit_once("/tag/") {
            let clean = tag_part
                .split(['?', '#', '/'])
                .next()
                .unwrap_or("")
                .trim();
            if !clean.is_empty() {
                return Ok(normalize_tag(clean));
            }
        }
    }

    Err(format!(
        "Failed querying latest PM3 release from GitHub ({repo}). Check internet/proxy connectivity."
    ))
}

fn validate_extracted_binary(bytes: &[u8], is_windows_pe: bool) -> Result<(), String> {
    if bytes.len() < 4096 {
        return Err("Extracted binary is unexpectedly truncated".to_string());
    }
    if is_windows_pe {
        if &bytes[0..2] != b"MZ" {
            return Err("Extracted Windows binary does not have valid PE ('MZ') header".to_string());
        }
    } else {
        let is_elf = &bytes[0..4] == b"\x7fELF";
        let is_macho = matches!(
            [bytes[0], bytes[1], bytes[2], bytes[3]],
            [0xCF, 0xFA, 0xED, 0xFE]
                | [0xFE, 0xED, 0xFA, 0xCF]
                | [0xCA, 0xFE, 0xBA, 0xBE]
                | [0xCE, 0xFA, 0xED, 0xFE]
        );
        if !is_elf && !is_macho {
            return Err("Extracted Unix binary does not have valid ELF/Mach-O header".to_string());
        }
    }
    Ok(())
}

fn replace_executable(target_exe: &Path, new_bytes: &[u8], paths: &PmPaths) -> Result<(), String> {
    let parent = target_exe
        .parent()
        .ok_or_else(|| format!("Invalid executable path {}", target_exe.display()))?;
    let pid = std::process::id();

    #[cfg(windows)]
    {
        let _ = paths;
        let new_tmp = parent.join(format!(".pm3-update-{pid}.exe.new"));
        let old_bak = old_exe_backup_path(target_exe);
        let _ = fs::remove_file(&new_tmp);
        let _ = fs::remove_file(&old_bak);

        {
            let mut f = OpenOptions::new()
                .create(true)
                .write(true)
                .truncate(true)
                .open(&new_tmp)
                .map_err(|e| {
                    format!(
                        "Cannot write update to {} ({e}). If installed in Program Files, run PowerShell as Administrator.",
                        parent.display()
                    )
                })?;
            f.write_all(new_bytes).map_err(|e| e.to_string())?;
            let _ = f.sync_all();
        }

        // Windows locks running .exe against overwrite/delete, so rename live exe -> .old first, then .new -> live exe!
        let mut moved_old = false;
        if target_exe.exists() {
            fs::rename(target_exe, &old_bak).map_err(|e| {
                let _ = fs::remove_file(&new_tmp);
                format!(
                    "Failed moving active {} to {}: {e}",
                    target_exe.display(),
                    old_bak.display()
                )
            })?;
            moved_old = true;
        }

        if let Err(e) = fs::rename(&new_tmp, target_exe) {
            if moved_old {
                let _ = fs::rename(&old_bak, target_exe);
            }
            let _ = fs::remove_file(&new_tmp);
            return Err(format!("Failed activating updated {}: {e}", target_exe.display()));
        }

        // Might fail with PermissionDenied if target_exe IS our own running process; cleaned up automatically on next launch!
        let _ = fs::remove_file(&old_bak);
        Ok(())
    }

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;

        let direct_tmp = parent.join(format!(".pm3.update.{pid}"));
        match OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .open(&direct_tmp)
        {
            Ok(mut f) => {
                f.write_all(new_bytes).map_err(|e| {
                    let _ = fs::remove_file(&direct_tmp);
                    e.to_string()
                })?;
                let _ = f.sync_all();
                drop(f);
                let _ = fs::set_permissions(&direct_tmp, fs::Permissions::from_mode(0o755));
                fs::rename(&direct_tmp, target_exe).map_err(|e| {
                    let _ = fs::remove_file(&direct_tmp);
                    format!("Failed replacing {}: {e}", target_exe.display())
                })?;
                Ok(())
            }
            Err(e) if e.kind() == std::io::ErrorKind::PermissionDenied => {
                // Target directory (e.g. /usr/local/bin) is root-owned while user ran `pm3 self-update` as non-root.
                // Stage verified binary inside user's ~/.pm2/backups and use `sudo install` ONLY for the binary swap,
                // keeping `~/.pm2` daemon & files owned by the normal user!
                let _ = paths.ensure_dirs();
                let staged = paths.backups_dir.join(format!(".pm3-staged-{pid}"));
                {
                    let mut f = OpenOptions::new()
                        .create(true)
                        .write(true)
                        .truncate(true)
                        .open(&staged)
                        .map_err(|se| format!("Cannot stage update in {}: {se}", staged.display()))?;
                    f.write_all(new_bytes).map_err(|se| se.to_string())?;
                    let _ = f.sync_all();
                }
                let _ = fs::set_permissions(&staged, fs::Permissions::from_mode(0o755));
                println!(
                    "[PM3] {} requires elevated permissions; invoking sudo to install updated binary...",
                    target_exe.display()
                );
                let status = Command::new("sudo")
                    .arg("install")
                    .arg("-m")
                    .arg("0755")
                    .arg(&staged)
                    .arg(target_exe)
                    .status();
                let _ = fs::remove_file(&staged);
                match status {
                    Ok(st) if st.success() => Ok(()),
                    _ => Err(format!(
                        "Permission denied updating {}. Re-run with: sudo pm3 self-update",
                        target_exe.display()
                    )),
                }
            }
            Err(e) => Err(format!(
                "Failed writing temporary update in {}: {e}",
                parent.display()
            )),
        }
    }
}

fn reload_daemon_after_update(
    updated_exe: &Path,
    paths: &PmPaths,
    snapshot_file: Option<&Path>,
) {
    // If user ran `sudo pm3 self-update`, avoid booting a root-owned daemon inside a non-root user's ~/.pm2!
    #[cfg(unix)]
    if unsafe { libc::geteuid() == 0 } {
        if let Ok(sudo_user) = env::var("SUDO_USER") {
            if !sudo_user.is_empty() && sudo_user != "root" {
                let mut cmd = Command::new("sudo");
                cmd.args(["-u", &sudo_user, "-H"])
                    .arg(updated_exe)
                    .arg("resurrect");
                if let Some(sf) = snapshot_file {
                    cmd.arg(sf);
                }
                let _ = cmd.status();
                return;
            }
        }
    }

    let mut cmd = Command::new(updated_exe);
    cmd.env("PM2_HOME", &paths.home)
        .env("PM3_HOME", &paths.home);
    if let Some(sf) = snapshot_file {
        cmd.arg("resurrect").arg(sf);
    } else if paths.dump_file.is_file() {
        cmd.arg("resurrect");
    } else {
        let _ = ensure_daemon_running(paths);
        return;
    }
    let _ = cmd.status();
}

// ============================================================================
// SemVer Comparison (`v3.42.0` vs `v3.43.0`)
// ============================================================================

pub fn compare_semver(a: &str, b: &str) -> Ordering {
    let (a_nums, a_pre) = parse_semver_parts(a);
    let (b_nums, b_pre) = parse_semver_parts(b);
    match a_nums.cmp(&b_nums) {
        Ordering::Equal => match (a_pre.is_empty(), b_pre.is_empty()) {
            (true, true) => Ordering::Equal,
            (true, false) => Ordering::Greater, // 1.0.0 > 1.0.0-rc.1
            (false, true) => Ordering::Less,
            (false, false) => a_pre.cmp(&b_pre),
        },
        other => other,
    }
}

fn parse_semver_parts(v: &str) -> ([u64; 3], String) {
    let clean = v.trim().trim_start_matches(['v', 'V']);
    let no_build = clean.split('+').next().unwrap_or(clean);
    let (core, pre) = match no_build.split_once('-') {
        Some((c, p)) => (c, p.to_string()),
        None => (no_build, String::new()),
    };
    let mut nums = [0u64; 3];
    for (i, part) in core.split('.').take(3).enumerate() {
        nums[i] = part.parse::<u64>().unwrap_or(0);
    }
    (nums, pre)
}

fn find_expected_sha256(sums_text: &str, archive_name: &str) -> Option<String> {
    for line in sums_text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let mut parts = trimmed.split_whitespace();
        let hash = parts.next()?;
        if hash.len() == 64 && hash.chars().all(|c| c.is_ascii_hexdigit()) {
            if let Some(fname_raw) = parts.next() {
                let fname = fname_raw.trim_start_matches('*');
                let base = Path::new(fname)
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or(fname);
                if base == archive_name {
                    return Some(hash.to_ascii_lowercase());
                }
            } else if sums_text.lines().count() == 1 {
                return Some(hash.to_ascii_lowercase());
            }
        }
    }
    None
}

// ============================================================================
// HTTPS / HTTP Download Helper (Zero Heavy TLS Crates; Respects System Proxy)
// ============================================================================

fn http_get_bytes(url: &str) -> Result<Vec<u8>, String> {
    // Direct built-in HTTP/1.1 client for local `http://127.0.0.1:...` / `http://localhost:...` mirrors & tests
    if let Some(rest) = url.strip_prefix("http://") {
        if rest.starts_with("127.0.0.1:") || rest.starts_with("localhost:") {
            return http_get_local_plain(rest);
        }
    }

    let tmp_path = env::temp_dir().join(format!(
        "pm3-dl-{}-{}.tmp",
        std::process::id(),
        now_epoch_ms()
    ));
    let _ = fs::remove_file(&tmp_path);

    let ok = download_to_file_via_os(url, &tmp_path);
    if !ok || !tmp_path.is_file() {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!("Failed downloading {url}"));
    }

    let data = fs::read(&tmp_path).map_err(|e| {
        let _ = fs::remove_file(&tmp_path);
        format!("Failed reading downloaded file: {e}")
    })?;
    let _ = fs::remove_file(&tmp_path);
    Ok(data)
}

fn http_get_local_plain(host_and_path: &str) -> Result<Vec<u8>, String> {
    let (host_port, path) = match host_and_path.split_once('/') {
        Some((h, p)) => (h, format!("/{p}")),
        None => (host_and_path, "/".to_string()),
    };
    let mut stream = TcpStream::connect(host_port)
        .map_err(|e| format!("Local HTTP connect to {host_port} failed: {e}"))?;
    let _ = stream.set_read_timeout(Some(Duration::from_secs(10)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(10)));
    write!(
        stream,
        "GET {path} HTTP/1.1\r\nHost: {host_port}\r\nUser-Agent: pm3-self-update\r\nConnection: close\r\n\r\n"
    )
    .map_err(|e| e.to_string())?;
    stream.flush().ok();

    let mut resp = Vec::new();
    stream.read_to_end(&mut resp).map_err(|e| e.to_string())?;
    let Some(hdr_end) = resp.windows(4).position(|w| w == b"\r\n\r\n") else {
        return Err("Malformed HTTP response".to_string());
    };
    let headers = String::from_utf8_lossy(&resp[..hdr_end]);
    let status_line = headers.lines().next().unwrap_or("");
    if !status_line.contains(" 200 ") {
        return Err(format!("HTTP error from {host_port}{path}: {status_line}"));
    }
    Ok(resp[hdr_end + 4..].to_vec())
}

fn download_to_file_via_os(url: &str, dest: &Path) -> bool {
    let curl_bin = if cfg!(windows) { "curl.exe" } else { "curl" };
    if Command::new(curl_bin)
        .args([
            "-fsSL",
            "--max-time",
            "120",
            "-H",
            "User-Agent: pm3-self-update",
            "-o",
        ])
        .arg(dest)
        .arg(url)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
    {
        return true;
    }

    #[cfg(not(windows))]
    {
        if Command::new("wget")
            .args([
                "-q",
                "--timeout=120",
                "--header=User-Agent: pm3-self-update",
                "-O",
            ])
            .arg(dest)
            .arg(url)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
        {
            return true;
        }
    }

    #[cfg(windows)]
    {
        let ps_url = url.replace('\'', "''");
        let ps_dest = dest.to_string_lossy().replace('\'', "''");
        let script = format!(
            "$ProgressPreference = 'SilentlyContinue'; \
             [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12; \
             Invoke-WebRequest -UseBasicParsing -Headers @{{'User-Agent'='pm3-self-update'}} -Uri '{ps_url}' -OutFile '{ps_dest}'"
        );
        if Command::new("powershell.exe")
            .args([
                "-NoProfile",
                "-NonInteractive",
                "-ExecutionPolicy",
                "Bypass",
                "-Command",
                &script,
            ])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
        {
            return true;
        }
    }

    false
}

fn resolve_redirect_url(url: &str) -> Option<String> {
    let curl_bin = if cfg!(windows) { "curl.exe" } else { "curl" };
    if let Ok(out) = Command::new(curl_bin)
        .args([
            "-fsSLI",
            "--max-time",
            "30",
            "-o",
            if cfg!(windows) { "NUL" } else { "/dev/null" },
            "-w",
            "%{url_effective}",
            url,
        ])
        .output()
    {
        if out.status.success() {
            let eff = String::from_utf8_lossy(&out.stdout).trim().to_string();
            if !eff.is_empty() {
                return Some(eff);
            }
        }
    }

    #[cfg(windows)]
    {
        let ps_url = url.replace('\'', "''");
        let script = format!(
            "$ProgressPreference = 'SilentlyContinue'; \
             [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12; \
             $r = [Net.HttpWebRequest]::Create('{ps_url}'); \
             $r.AllowAutoRedirect = $true; \
             $r.UserAgent = 'pm3-self-update'; \
             $resp = $r.GetResponse(); \
             Write-Output $resp.ResponseUri.AbsoluteUri; \
             $resp.Close()"
        );
        if let Ok(out) = Command::new("powershell.exe")
            .args([
                "-NoProfile",
                "-NonInteractive",
                "-ExecutionPolicy",
                "Bypass",
                "-Command",
                &script,
            ])
            .output()
        {
            if out.status.success() {
                let eff = String::from_utf8_lossy(&out.stdout).trim().to_string();
                if !eff.is_empty() {
                    return Some(eff);
                }
            }
        }
    }

    None
}

// ============================================================================
// Pure-Rust Archive Extractors (`.tar.gz` and `.zip` via `flate2`)
// ============================================================================

pub fn extract_binary_from_tar_gz(archive_bytes: &[u8], bin_name: &str) -> Result<Vec<u8>, String> {
    let mut gz = GzDecoder::new(archive_bytes);
    let mut tar = Vec::new();
    gz.read_to_end(&mut tar)
        .map_err(|e| format!("Invalid .tar.gz archive: {e}"))?;

    let mut pos = 0usize;
    while pos + 512 <= tar.len() {
        let hdr = &tar[pos..pos + 512];
        pos += 512;
        if hdr.iter().all(|&b| b == 0) {
            break;
        }

        let name = read_cstr(&hdr[0..100]);
        let prefix = read_cstr(&hdr[345..500]);
        let full_name = if prefix.is_empty() {
            name
        } else {
            format!("{prefix}/{name}")
        };

        let size_str = read_cstr(&hdr[124..136]);
        let size = usize::from_str_radix(size_str.trim(), 8).unwrap_or(0);
        let typeflag = hdr[156];

        if pos + size > tar.len() {
            return Err("Truncated tar entry in release archive".to_string());
        }

        let entry_fname = Path::new(&full_name)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("");
        if (typeflag == b'0' || typeflag == 0) && entry_fname == bin_name {
            return Ok(tar[pos..pos + size].to_vec());
        }

        let padded = (size + 511) & !511;
        pos = pos.saturating_add(padded);
    }

    Err(format!("Binary '{bin_name}' not found inside .tar.gz archive"))
}

fn read_cstr(bytes: &[u8]) -> String {
    let end = bytes.iter().position(|&b| b == 0).unwrap_or(bytes.len());
    String::from_utf8_lossy(&bytes[..end]).trim().to_string()
}

pub fn extract_binary_from_zip(archive_bytes: &[u8], bin_name: &str) -> Result<Vec<u8>, String> {
    if archive_bytes.len() < 22 {
        return Err("Invalid .zip archive (too short)".to_string());
    }
    // Locate End of Central Directory (EOCD) signature 0x06054b50 from end
    let min_eocd = archive_bytes.len().saturating_sub(65_557);
    let mut eocd_off = None;
    let mut i = archive_bytes.len() - 22;
    loop {
        if archive_bytes[i..i + 4] == [0x50, 0x4b, 0x05, 0x06] {
            eocd_off = Some(i);
            break;
        }
        if i <= min_eocd {
            break;
        }
        i -= 1;
    }
    let eocd = eocd_off.ok_or_else(|| "Invalid .zip archive (EOCD not found)".to_string())?;
    let cd_entries = u16::from_le_bytes([archive_bytes[eocd + 10], archive_bytes[eocd + 11]]) as usize;
    let cd_offset = u32::from_le_bytes([
        archive_bytes[eocd + 16],
        archive_bytes[eocd + 17],
        archive_bytes[eocd + 18],
        archive_bytes[eocd + 19],
    ]) as usize;

    let mut pos = cd_offset;
    for _ in 0..cd_entries {
        if pos + 46 > archive_bytes.len() || archive_bytes[pos..pos + 4] != [0x50, 0x4b, 0x01, 0x02] {
            return Err("Corrupt .zip central directory entry".to_string());
        }
        let method = u16::from_le_bytes([archive_bytes[pos + 10], archive_bytes[pos + 11]]);
        let comp_size = u32::from_le_bytes([
            archive_bytes[pos + 20],
            archive_bytes[pos + 21],
            archive_bytes[pos + 22],
            archive_bytes[pos + 23],
        ]) as usize;
        let uncomp_size = u32::from_le_bytes([
            archive_bytes[pos + 24],
            archive_bytes[pos + 25],
            archive_bytes[pos + 26],
            archive_bytes[pos + 27],
        ]) as usize;
        let fname_len = u16::from_le_bytes([archive_bytes[pos + 28], archive_bytes[pos + 29]]) as usize;
        let extra_len = u16::from_le_bytes([archive_bytes[pos + 30], archive_bytes[pos + 31]]) as usize;
        let comment_len = u16::from_le_bytes([archive_bytes[pos + 32], archive_bytes[pos + 33]]) as usize;
        let local_off = u32::from_le_bytes([
            archive_bytes[pos + 42],
            archive_bytes[pos + 43],
            archive_bytes[pos + 44],
            archive_bytes[pos + 45],
        ]) as usize;

        if pos + 46 + fname_len > archive_bytes.len() {
            return Err("Truncated .zip central directory filename".to_string());
        }
        let raw_name = String::from_utf8_lossy(&archive_bytes[pos + 46..pos + 46 + fname_len]);
        let normalized = raw_name.replace('\\', "/");
        let base_name = normalized.rsplit('/').next().unwrap_or(&normalized);

        if base_name.eq_ignore_ascii_case(bin_name) && !normalized.ends_with('/') {
            if local_off + 30 > archive_bytes.len()
                || archive_bytes[local_off..local_off + 4] != [0x50, 0x4b, 0x03, 0x04]
            {
                return Err("Invalid .zip local file header".to_string());
            }
            let l_fname = u16::from_le_bytes([
                archive_bytes[local_off + 26],
                archive_bytes[local_off + 27],
            ]) as usize;
            let l_extra = u16::from_le_bytes([
                archive_bytes[local_off + 28],
                archive_bytes[local_off + 29],
            ]) as usize;
            let data_start = local_off + 30 + l_fname + l_extra;
            let data_end = data_start.saturating_add(comp_size);
            if data_end > archive_bytes.len() {
                return Err("Truncated .zip compressed payload".to_string());
            }
            let slice = &archive_bytes[data_start..data_end];
            return match method {
                0 => Ok(slice.to_vec()),
                8 => {
                    let mut dec = DeflateDecoder::new(slice);
                    let mut out = Vec::with_capacity(uncomp_size);
                    dec.read_to_end(&mut out)
                        .map_err(|e| format!("ZIP deflate error: {e}"))?;
                    Ok(out)
                }
                other => Err(format!("Unsupported .zip compression method {other}")),
            };
        }

        pos += 46 + fname_len + extra_len + comment_len;
    }

    Err(format!("Binary '{bin_name}' not found inside .zip archive"))
}

// ============================================================================
// Pure-Rust FIPS 180-4 SHA-256 Implementation (Zero External Crates)
// ============================================================================

pub fn sha256_hex(data: &[u8]) -> String {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];

    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];

    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut padded = Vec::with_capacity(data.len() + 72);
    padded.extend_from_slice(data);
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in padded.chunks_exact(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            let j = i * 4;
            w[i] = u32::from_be_bytes([chunk[j], chunk[j + 1], chunk[j + 2], chunk[j + 3]]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }

        let (mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh) =
            (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7]);

        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }

        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }

    format!(
        "{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}",
        h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7]
    )
}
