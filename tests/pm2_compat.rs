use pm3::backup::{load_pm2_dump, LogRotateSettings};
use pm3::config::{load_ecosystem_file, parse_dotenv};
use pm3::cron_watch::CronSchedule;
use pm3::logrotate::rotate_logs_if_needed;
use pm3::model::{parse_byte_size, parse_duration_ms, ExecMode};
use pm3::paths::PmPaths;
use pm3::self_update::{
    compare_semver, extract_binary_from_tar_gz, extract_binary_from_zip, sha256_hex,
};
use pm3::tui::tail_last_lines;
use serde_json::Value;
use std::fs;
use std::path::PathBuf;
use std::process::Command;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

fn temp_test_dir(tag: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!("pm3_test_{tag}_{}_{nanos}", std::process::id()));
    fs::create_dir_all(&dir).unwrap();
    dir
}

#[test]
fn parses_real_world_pm2_dump_and_falls_back_to_bak() {
    let home = temp_test_dir("dump_compat");
    let paths = PmPaths::from_home(home.clone());
    paths.ensure_dirs().unwrap();

    let real_pm2_dump = r#"[
      {
        "PATH": "/usr/local/bin:/usr/bin:/bin",
        "PM2_HOME": "/tmp/mock_pm2",
        "NODE_APP_INSTANCE": 0,
        "_tree_pids": [1227],
        "args": ["-c", "./frpc -c frpc.toml"],
        "automation": true,
        "autorestart": true,
        "autostart": true,
        "axm_actions": [],
        "axm_dynamic": {},
        "axm_monitor": {},
        "axm_options": {},
        "created_at": 1791008205407,
        "env": {
          "CUSTOM_TOKEN": "abc123",
          "PORT": "8080"
        },
        "exec_interpreter": "none",
        "exec_mode": "fork_mode",
        "exit_code": 0,
        "filter_env": [],
        "instance_var": "NODE_APP_INSTANCE",
        "kill_retry_time": 100,
        "km_link": false,
        "merge_logs": true,
        "name": "frpc",
        "namespace": "default",
        "node_args": [],
        "pm_cwd": "/tmp",
        "pm_err_log_path": "/tmp/mock_pm2/logs/frpc-error.log",
        "pm_exec_path": "/usr/bin/bash",
        "pm_out_log_path": "/tmp/mock_pm2/logs/frpc-out.log",
        "pm_pid_path": "/tmp/mock_pm2/pids/frpc-1.pid",
        "pm_uptime": 1792819143111,
        "pmx": true,
        "restart_delay": 1000,
        "restart_time": 7,
        "status": "online",
        "treekill": true,
        "unique_id": "0e2289ea-58c5-4f9a-84c7-2068b960552d",
        "unstable_restarts": 0,
        "username": "masoud",
        "version": "N/A",
        "vizion": true,
        "vizion_running": false,
        "watch": false,
        "windowsHide": true
      }
    ]"#;

    fs::write(&paths.dump_file, real_pm2_dump).unwrap();
    let (apps, used) = load_pm2_dump(&paths, None).unwrap();
    assert_eq!(used, paths.dump_file);
    assert_eq!(apps.len(), 1);
    let app = &apps[0];
    assert_eq!(app.name, "frpc");
    assert_eq!(app.script, "/usr/bin/bash");
    assert_eq!(app.interpreter, "none");
    assert_eq!(app.args, vec!["-c", "./frpc -c frpc.toml"]);
    assert_eq!(app.restart_delay_ms, 1000);
    assert_eq!(app.restored_restart_time, Some(7));
    assert_eq!(app.env.get("CUSTOM_TOKEN").map(String::as_str), Some("abc123"));
    assert!(app.extra_pm2_fields.contains_key("vizion"));

    // Corrupt primary dump.pm2 and verify automatic fallback to dump.pm2.bak!
    fs::copy(&paths.dump_file, &paths.dump_bak_file).unwrap();
    fs::write(&paths.dump_file, "{corrupt_json").unwrap();
    let (bak_apps, used_bak) = load_pm2_dump(&paths, None).unwrap();
    assert_eq!(used_bak, paths.dump_bak_file);
    assert_eq!(bak_apps.len(), 1);
    assert_eq!(bak_apps[0].name, "frpc");

    let _ = fs::remove_dir_all(&home);
}

#[test]
fn parses_js_yaml_toml_and_dotenv_without_nodejs() {
    let dir = temp_test_dir("ecosystems");

    // 1. ecosystem.config.js (with comments, single quotes, trailing commas, __dirname, || fallback, deploy)
    let js_path = dir.join("ecosystem.config.js");
    fs::write(
        &js_path,
        r#"
        // PM2 JS config without needing Node installed!
        const path = require('path');
        module.exports = {
          apps: [
            {
              name: 'web-api',
              script: './server.js',
              cwd: __dirname,
              instances: 'max',
              exec_mode: 'cluster',
              max_memory_restart: '256M',
              min_uptime: '5s',
              env: {
                NODE_ENV: 'development',
                PORT: process.env.NONEXISTENT_PM3_PORT || 4500,
              },
              env_production: {
                NODE_ENV: 'production',
                PORT: 8080,
              },
            },
          ],
          deploy: {
            production: {
              user: 'ubuntu',
              host: ['10.0.0.1', '10.0.0.2'],
              ref: 'origin/main',
              repo: 'git@github.com:org/web-api.git',
              path: '/var/www/web-api',
              'post-deploy': 'pm3 reload ecosystem.config.js --env production',
            }
          }
        };
        "#,
    )
    .unwrap();

    let mut eco_js = load_ecosystem_file(&js_path).unwrap();
    assert_eq!(eco_js.apps.len(), 1);
    assert_eq!(eco_js.apps[0].name, "web-api");
    assert_eq!(eco_js.apps[0].instances, 0);
    assert_eq!(eco_js.apps[0].exec_mode, ExecMode::Cluster);
    assert_eq!(eco_js.apps[0].max_memory_restart, Some(256 * 1024 * 1024));
    assert_eq!(eco_js.apps[0].min_uptime_ms, 5000);
    assert_eq!(eco_js.apps[0].env.get("PORT").map(String::as_str), Some("4500"));
    eco_js.apps[0].apply_env_profile(Some("production"));
    assert_eq!(eco_js.apps[0].env.get("PORT").map(String::as_str), Some("8080"));
    assert_eq!(eco_js.deploy["production"].hosts.len(), 2);

    // 2. ecosystem.yml
    let yml_path = dir.join("ecosystem.yml");
    fs::write(
        &yml_path,
        r#"
apps:
  - name: worker
    script: ./worker.py
    instances: 2
    autorestart: true
    env:
      QUEUE: critical
"#,
    )
    .unwrap();
    let eco_yml = load_ecosystem_file(&yml_path).unwrap();
    assert_eq!(eco_yml.apps.len(), 1);
    assert_eq!(eco_yml.apps[0].name, "worker");
    assert_eq!(eco_yml.apps[0].instances, 2);
    assert_eq!(
        eco_yml.apps[0].env.get("QUEUE").map(String::as_str),
        Some("critical")
    );

    // 3. ecosystem.toml
    let toml_path = dir.join("ecosystem.toml");
    fs::write(
        &toml_path,
        r#"
[[apps]]
name = "rust-gateway"
script = "/usr/local/bin/gateway"
interpreter = "none"
max_memory_restart = "128M"

[apps.env]
RUST_LOG = "info"
"#,
    )
    .unwrap();
    let eco_toml = load_ecosystem_file(&toml_path).unwrap();
    assert_eq!(eco_toml.apps.len(), 1);
    assert_eq!(eco_toml.apps[0].name, "rust-gateway");
    assert_eq!(eco_toml.apps[0].max_memory_restart, Some(128 * 1024 * 1024));
    assert_eq!(
        eco_toml.apps[0].env.get("RUST_LOG").map(String::as_str),
        Some("info")
    );

    // 4. .env
    let env_map = parse_dotenv("export DB_HOST=\"127.0.0.1\"\nPORT=9090 # inline comment\n");
    assert_eq!(env_map.get("DB_HOST").map(String::as_str), Some("127.0.0.1"));
    assert_eq!(env_map.get("PORT").map(String::as_str), Some("9090"));

    assert_eq!(parse_byte_size("512K"), Some(512 * 1024));
    assert_eq!(parse_duration_ms("2m"), Some(120_000));
    assert!(CronSchedule::parse("*/5 * * * *").is_ok());

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn native_gzip_logrotate_and_reverse_tail_work() {
    let dir = temp_test_dir("logrotate");
    let log_file = dir.join("heavy-out.log");
    let mut payload = String::new();
    for i in 1..=500 {
        payload.push_str(&format!("log line number {i}\n"));
    }
    fs::write(&log_file, payload.as_bytes()).unwrap();

    let last_3 = tail_last_lines(&log_file, 3);
    assert_eq!(
        last_3,
        vec![
            "log line number 498",
            "log line number 499",
            "log line number 500"
        ]
    );

    let settings = LogRotateSettings {
        enabled: true,
        max_size_bytes: 1024,
        retain: 2,
        compress: true,
        worker_interval_secs: 10,
    };
    rotate_logs_if_needed(&[log_file.clone()], &settings);

    // Live file truncated to 0 bytes in-place, and `.log.gz` archive created!
    assert_eq!(fs::metadata(&log_file).unwrap().len(), 0);
    let gz_count = fs::read_dir(&dir)
        .unwrap()
        .flatten()
        .filter(|e| e.file_name().to_string_lossy().ends_with(".log.gz"))
        .count();
    assert_eq!(gz_count, 1);

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn end_to_end_daemon_lifecycle_scale_save_resurrect_and_backup() {
    let home = temp_test_dir("e2e_daemon");
    let bin = env!("CARGO_BIN_EXE_pm3");

    let run_pm3 = |args: &[&str]| -> String {
        let out = Command::new(bin)
            .args(args)
            .env("PM3_HOME", &home)
            .output()
            .expect("failed running pm3 binary");
        assert!(
            out.status.success(),
            "pm3 {:?} failed:\nstdout: {}\nstderr: {}",
            args,
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8_lossy(&out.stdout).into_owned()
    };

    // 1. Start a lightweight background shell loop
    let worker_cmd = if cfg!(windows) {
        "echo hello-pm3 && ping -n 31 127.0.0.1 >NUL"
    } else {
        "echo hello-pm3 && sleep 30"
    };
    run_pm3(&[
        "start",
        worker_cmd,
        "--name",
        "demo-worker",
    ]);
    std::thread::sleep(Duration::from_millis(250));

    // 2. Verify PM2-compatible `jlist` JSON & captured stdout log
    let jlist_raw = run_pm3(&["jlist"]);
    let jlist: Value = serde_json::from_str(&jlist_raw).unwrap();
    let arr = jlist.as_array().unwrap();
    assert_eq!(arr.len(), 1);
    assert_eq!(arr[0]["name"], "demo-worker");
    assert_eq!(arr[0]["pm2_env"]["status"], "online");
    assert!(arr[0]["pid"].as_u64().unwrap() > 0);

    let log_out = run_pm3(&["logs", "demo-worker", "--nostream", "--raw"]);
    assert!(log_out.contains("hello-pm3"));

    // 3. Dynamically scale 1 -> 3 instances
    run_pm3(&["scale", "demo-worker", "3"]);
    let jlist_scaled: Value = serde_json::from_str(&run_pm3(&["jlist"])).unwrap();
    assert_eq!(jlist_scaled.as_array().unwrap().len(), 3);

    // 4. Save `dump.pm2`, create portable `.pm3bak.gz` backup, delete all, and resurrect!
    run_pm3(&["save"]);
    assert!(home.join("dump.pm2").is_file());
    let bak_archive = home.join("test-bundle.pm3bak.gz");
    run_pm3(&["backup", "create", bak_archive.to_str().unwrap()]);
    assert!(bak_archive.is_file());

    run_pm3(&["delete", "all"]);
    let empty_jlist: Value = serde_json::from_str(&run_pm3(&["jlist"])).unwrap();
    assert_eq!(empty_jlist.as_array().unwrap().len(), 0);

    run_pm3(&["resurrect"]);
    let resurrected: Value = serde_json::from_str(&run_pm3(&["jlist"])).unwrap();
    assert_eq!(resurrected.as_array().unwrap().len(), 3);

    // 5. Shut down daemon cleanly
    run_pm3(&["kill"]);
    assert!(!home.join("pm3.sock").exists());

    let _ = fs::remove_dir_all(&home);
}

fn build_mock_tar_gz(entry_path: &str, payload: &[u8]) -> Vec<u8> {
    use flate2::write::GzEncoder;
    use flate2::Compression;
    use std::io::Write;

    let mut tar = Vec::new();
    let mut hdr = [0u8; 512];
    let name_bytes = entry_path.as_bytes();
    hdr[..name_bytes.len()].copy_from_slice(name_bytes);
    hdr[100..107].copy_from_slice(b"0000755");
    let size_oct = format!("{:011o}", payload.len());
    hdr[124..135].copy_from_slice(size_oct.as_bytes());
    hdr[148..156].fill(b' ');
    hdr[156] = b'0';
    let chksum: u32 = hdr.iter().map(|&b| b as u32).sum();
    let chk_oct = format!("{chksum:06o}\0 ");
    hdr[148..156].copy_from_slice(chk_oct.as_bytes());

    tar.extend_from_slice(&hdr);
    tar.extend_from_slice(payload);
    let pad = (512 - (payload.len() % 512)) % 512;
    tar.extend(std::iter::repeat(0u8).take(pad));
    tar.extend_from_slice(&[0u8; 1024]); // EOF blocks

    let mut gz = GzEncoder::new(Vec::new(), Compression::fast());
    gz.write_all(&tar).unwrap();
    gz.finish().unwrap()
}

fn build_mock_deflated_zip(entry_path: &str, payload: &[u8]) -> Vec<u8> {
    use flate2::write::DeflateEncoder;
    use flate2::Compression;
    use std::io::Write;

    let mut enc = DeflateEncoder::new(Vec::new(), Compression::fast());
    enc.write_all(payload).unwrap();
    let compressed = enc.finish().unwrap();
    let fname = entry_path.as_bytes();

    let mut zip = Vec::new();
    // Local file header (0x04034b50)
    zip.extend_from_slice(&[0x50, 0x4b, 0x03, 0x04]);
    zip.extend_from_slice(&20u16.to_le_bytes()); // version needed
    zip.extend_from_slice(&0u16.to_le_bytes()); // flags
    zip.extend_from_slice(&8u16.to_le_bytes()); // method = Deflate
    zip.extend_from_slice(&0u16.to_le_bytes()); // mtime
    zip.extend_from_slice(&0u16.to_le_bytes()); // mdate
    zip.extend_from_slice(&0u32.to_le_bytes()); // crc32
    zip.extend_from_slice(&(compressed.len() as u32).to_le_bytes());
    zip.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    zip.extend_from_slice(&(fname.len() as u16).to_le_bytes());
    zip.extend_from_slice(&0u16.to_le_bytes()); // extra len
    zip.extend_from_slice(fname);
    zip.extend_from_slice(&compressed);

    let cd_offset = zip.len() as u32;
    // Central directory header (0x02014b50)
    zip.extend_from_slice(&[0x50, 0x4b, 0x01, 0x02]);
    zip.extend_from_slice(&20u16.to_le_bytes());
    zip.extend_from_slice(&20u16.to_le_bytes());
    zip.extend_from_slice(&0u16.to_le_bytes());
    zip.extend_from_slice(&8u16.to_le_bytes()); // method = Deflate
    zip.extend_from_slice(&0u16.to_le_bytes());
    zip.extend_from_slice(&0u16.to_le_bytes());
    zip.extend_from_slice(&0u32.to_le_bytes());
    zip.extend_from_slice(&(compressed.len() as u32).to_le_bytes());
    zip.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    zip.extend_from_slice(&(fname.len() as u16).to_le_bytes());
    zip.extend_from_slice(&0u16.to_le_bytes());
    zip.extend_from_slice(&0u16.to_le_bytes());
    zip.extend_from_slice(&0u16.to_le_bytes());
    zip.extend_from_slice(&0u16.to_le_bytes());
    zip.extend_from_slice(&0u32.to_le_bytes());
    zip.extend_from_slice(&0u32.to_le_bytes()); // local header offset = 0
    zip.extend_from_slice(fname);
    let cd_size = (zip.len() as u32) - cd_offset;

    // EOCD (0x06054b50)
    zip.extend_from_slice(&[0x50, 0x4b, 0x05, 0x06]);
    zip.extend_from_slice(&0u16.to_le_bytes());
    zip.extend_from_slice(&0u16.to_le_bytes());
    zip.extend_from_slice(&1u16.to_le_bytes());
    zip.extend_from_slice(&1u16.to_le_bytes());
    zip.extend_from_slice(&cd_size.to_le_bytes());
    zip.extend_from_slice(&cd_offset.to_le_bytes());
    zip.extend_from_slice(&0u16.to_le_bytes());
    zip
}

#[test]
fn self_update_sha256_archive_extractors_and_e2e_binary_replacement() {
    use std::cmp::Ordering;
    use std::io::{BufRead, BufReader, Write};
    use std::net::TcpListener;
    use std::sync::Arc;

    // 1. FIPS 180-4 SHA-256 standard vectors & SemVer ordering
    assert_eq!(
        sha256_hex(b""),
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    );
    assert_eq!(
        sha256_hex(b"abc"),
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    );
    assert_eq!(compare_semver("3.42.0", "v3.43.0"), Ordering::Less);
    assert_eq!(compare_semver("3.42.0", "v3.42.0"), Ordering::Equal);
    assert_eq!(compare_semver("3.43.0-rc.1", "3.43.0"), Ordering::Less);

    // 2. Both .tar.gz and .zip pure-Rust extractors
    let mut mock_elf = vec![0x7f, b'E', b'L', b'F'];
    mock_elf.extend((0..5000).map(|i| (i % 251) as u8));
    let tgz = build_mock_tar_gz("pm3-x86_64-unknown-linux-musl/pm3", &mock_elf);
    assert_eq!(extract_binary_from_tar_gz(&tgz, "pm3").unwrap(), mock_elf);

    let mut mock_pe = vec![b'M', b'Z'];
    mock_pe.extend((0..5000).map(|i| ((i * 7) % 253) as u8));
    let zip = build_mock_deflated_zip("pm3-x86_64-pc-windows-msvc\\pm3.exe", &mock_pe);
    assert_eq!(extract_binary_from_zip(&zip, "pm3.exe").unwrap(), mock_pe);

    // 3. End-to-end `pm3 self-update --check` & `pm3 self-update` against local HTTP release server
    let dir = temp_test_dir("self_update_e2e");
    let home = dir.join("pm_home");
    let bin = env!("CARGO_BIN_EXE_pm3");
    let real_bin_bytes = fs::read(bin).unwrap();

    let (archive_name, sums_name, archive_bytes, target_bin_path) = if cfg!(windows) {
        let aname = if cfg!(target_arch = "aarch64") {
            "pm3-aarch64-pc-windows-msvc.zip"
        } else {
            "pm3-x86_64-pc-windows-msvc.zip"
        };
        let z = build_mock_deflated_zip("pm3-win/pm3.exe", &real_bin_bytes);
        (aname, "SHA256SUMS-windows.txt", z, dir.join("installed-pm3.exe"))
    } else if cfg!(target_os = "macos") {
        let aname = if cfg!(target_arch = "aarch64") {
            "pm3-aarch64-apple-darwin.tar.gz"
        } else {
            "pm3-x86_64-apple-darwin.tar.gz"
        };
        let t = build_mock_tar_gz("pm3-mac/pm3", &real_bin_bytes);
        (aname, "SHA256SUMS-macos.txt", t, dir.join("installed-pm3"))
    } else {
        let aname = if cfg!(target_arch = "aarch64") {
            "pm3-aarch64-unknown-linux-musl.tar.gz"
        } else {
            "pm3-x86_64-unknown-linux-musl.tar.gz"
        };
        let t = build_mock_tar_gz("pm3-linux/pm3", &real_bin_bytes);
        (aname, "SHA256SUMS-linux.txt", t, dir.join("installed-pm3"))
    };

    // Seed target binary with dummy old bytes to verify `pm3 self-update` replaces it with `real_bin_bytes`!
    fs::write(&target_bin_path, b"old-placeholder-binary").unwrap();

    let archive_hash = sha256_hex(&archive_bytes);
    let sums_body = format!("{archive_hash}  {archive_name}\n").into_bytes();
    let latest_json = br#"{"tag_name":"v99.1.0"}"#.to_vec();

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let shared_archive = Arc::new(archive_bytes);
    let shared_sums = Arc::new(sums_body);
    let shared_json = Arc::new(latest_json);
    let aname_owned = archive_name.to_string();
    let sname_owned = sums_name.to_string();

    std::thread::spawn(move || {
        for stream in listener.incoming().flatten().take(6) {
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut req_line = String::new();
            if reader.read_line(&mut req_line).is_err() {
                continue;
            }
            loop {
                let mut h = String::new();
                if reader.read_line(&mut h).unwrap_or(0) == 0 || h == "\r\n" || h == "\n" {
                    break;
                }
            }
            let uri = req_line.split_whitespace().nth(1).unwrap_or("/");
            let (status, body): (&str, &[u8]) = if uri == "/latest" {
                ("200 OK", &shared_json)
            } else if uri.ends_with(&aname_owned) {
                ("200 OK", &shared_archive)
            } else if uri.ends_with(&sname_owned) {
                ("200 OK", &shared_sums)
            } else {
                ("404 Not Found", b"not found")
            };
            let mut w = stream;
            let _ = write!(
                w,
                "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            let _ = w.write_all(body);
        }
    });

    let base_url = format!("http://{addr}");

    // `--check` must detect v99.1.0 without modifying target binary
    let check_out = Command::new(bin)
        .args(["self-update", "--check"])
        .env("PM3_HOME", &home)
        .env("PM3_UPDATE_BASE_URL", &base_url)
        .env("PM3_SELF_UPDATE_TARGET", &target_bin_path)
        .output()
        .unwrap();
    assert!(check_out.status.success());
    let check_stdout = String::from_utf8_lossy(&check_out.stdout);
    assert!(check_stdout.contains("v99.1.0"), "stdout was: {check_stdout}");
    assert_eq!(fs::read(&target_bin_path).unwrap(), b"old-placeholder-binary");

    // Full `self-update` must verify SHA-256 and atomically replace `target_bin_path`!
    let upd_out = Command::new(bin)
        .args(["self-update"])
        .env("PM3_HOME", &home)
        .env("PM3_UPDATE_BASE_URL", &base_url)
        .env("PM3_SELF_UPDATE_TARGET", &target_bin_path)
        .output()
        .unwrap();
    assert!(
        upd_out.status.success(),
        "self-update failed:\nstdout: {}\nstderr: {}",
        String::from_utf8_lossy(&upd_out.stdout),
        String::from_utf8_lossy(&upd_out.stderr)
    );
    assert_eq!(fs::read(&target_bin_path).unwrap().len(), real_bin_bytes.len());

    let _ = fs::remove_dir_all(&dir);
}
