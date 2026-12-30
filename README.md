# PM3

A single-binary, zero-dependency, **PM2-compatible process manager** written in pure Rust.

PM3 directly reads and writes your existing `~/.pm2` directory (`dump.pm2`, `dump.pm2.bak`, `logs/*`, `pids/*`, `module_conf.json`) and supports PM2 ecosystem files (`ecosystem.config.js`, `.cjs`, `.mjs`, `.json`, `.yaml`, `.toml`, `.env`) — **with no Node.js runtime or extra packages required**.

---

## Why PM3?

| Metric | PM2 (Node.js + `pm2-logrotate`) | **PM3 (Static Rust)** |
| --- | --- | --- |
| **Dependencies** | Node.js + npm (~120+ MB) | **None** (single static binary, ~1.1 MB) |
| **Daemon Memory (RSS)** | ~70 – 140 MB | **~3 MB** |
| **Idle CPU Usage** | Periodic polling wakeups | **0.00%** (`poll` + `SIGCHLD` + `inotify`) |
| **Log Redirection Overhead** | Pipes through V8 event loop | **0.00%** (direct kernel `O_APPEND` FD) |
| **Log Rotation** | Separate Node worker (~60 MB) | **Built-in Gzip rotator** (reads `module_conf.json`) |
| **Static / SPA Server (`serve`)** | Node HTTP server | **Built-in Rust HTTP/1.1 + SPA + Basic Auth** |
| **`ecosystem.config.js` Parsing** | Requires Node.js | **Native JS/JSON5/YAML/TOML parser** |

---

## Installation

### Download Prebuilt Portable Binary (Recommended)

Grab the archive for your platform from the [**Releases page**](https://github.com/masoud92m/pm3/releases/latest):

| Platform | Archive |
| --- | --- |
| Linux `x86_64` (100% static `musl`) | `pm3-x86_64-unknown-linux-musl.tar.gz` |
| Linux `ARM64` (100% static `musl`) | `pm3-aarch64-unknown-linux-musl.tar.gz` |
| macOS Apple Silicon (`M1–M4`) | `pm3-aarch64-apple-darwin.tar.gz` |
| macOS Intel (`x86_64`) | `pm3-x86_64-apple-darwin.tar.gz` |
| Windows `x86_64` (static CRT `.exe`) | `pm3-x86_64-pc-windows-msvc.zip` |
| Windows `ARM64` (static CRT `.exe`) | `pm3-aarch64-pc-windows-msvc.zip` |

#### Linux `x86_64`
```bash
curl -fsSL https://github.com/masoud92m/pm3/releases/latest/download/pm3-x86_64-unknown-linux-musl.tar.gz | tar -xz
cd pm3-x86_64-unknown-linux-musl
sudo ./install.sh
```

#### Linux `ARM64`
```bash
curl -fsSL https://github.com/masoud92m/pm3/releases/latest/download/pm3-aarch64-unknown-linux-musl.tar.gz | tar -xz
cd pm3-aarch64-unknown-linux-musl
sudo ./install.sh
```

#### Windows `x86_64` (PowerShell)
```powershell
Invoke-WebRequest -Uri "https://github.com/masoud92m/pm3/releases/latest/download/pm3-x86_64-pc-windows-msvc.zip" -OutFile pm3.zip
Expand-Archive pm3.zip -DestinationPath . -Force
cd .\pm3-x86_64-pc-windows-msvc
.\install.ps1
```

#### Verify Checksums (Optional)
Download `SHA256SUMS-linux.txt`, `SHA256SUMS-macos.txt`, or `SHA256SUMS-windows.txt` from the release page and run:
```bash
sha256sum -c SHA256SUMS-linux.txt --ignore-missing
```

---

## Migrating from PM2 (Safe & Reversible)

Running `sudo ./install.sh` opens an interactive dashboard showing the live status, RAM usage, and boot service state of both PM2 and PM3 — **without uninstalling PM2**:

```text
1) Install & Switch to PM3
   Copies pm3 to /usr/local/bin, saves your current PM2 process list,
   backs up & disables pm2-<user>.service, enables pm3-<user>.service,
   and resurrects all saved services under PM3.

2) Rollback & Switch to PM2
   Saves the current PM3 process list back to ~/.pm2/dump.pm2, disables
   pm3-<user>.service, restores pm2-<user>.service, and resurrects
   everything back under PM2.

3) Exit
```

Both tools share the exact same `~/.pm2` folder (`$PM2_HOME`), so switching back and forth is lossless.

You can also run it non-interactively:
```bash
sudo ./install.sh --status        # Show live PM2/PM3 status only
sudo ./install.sh --install       # Install & switch to PM3
sudo ./install.sh --restore-pm2   # Switch back to PM2
```

---

## Usage

### Process Lifecycle
```bash
pm3 start app.js --name api -i max --max-memory-restart 256M
pm3 start "./my-binary -c config.toml" --name worker
pm3 start ecosystem.config.js --env production

pm3 restart api --update-env
pm3 reload api                    # Rolling sequential reload
pm3 scale api +2                  # Scale up/down dynamically (N, +N, -N, max)
pm3 stop all
pm3 delete api
pm3 reset api                     # Reset restart counters
pm3 sendSignal SIGUSR2 api        # Send any POSIX signal
```

### Monitoring & Inspection
```bash
pm3 ls                            # Process table (status, CPU, RAM, uptime, restarts)
pm3 monit                         # Interactive full-screen TUI dashboard
pm3 describe api                  # Detailed metadata, Git branch/commit, log sizes, child tree
pm3 jlist                         # PM2-schema JSON output for scripts & integrations
pm3 env api                       # Print process environment variables
pm3 ping                          # Daemon health check & IPC latency
pm3 report                        # Diagnostic report of ~/.pm2 files and daemon state
```

### Logs & Built-in Log Rotation
```bash
pm3 logs                          # Live stream via kernel inotify
pm3 logs api --lines 100 --err    # Fast reverse-seek tail on multi-GB logs
pm3 logs api --nostream --raw     # Print last lines and exit
pm3 flush                         # Safely truncate logs in-place (zero sparse holes)
pm3 reloadLogs                    # Trigger immediate rotation check

# Compatible with PM2's module_conf.json (pm2-logrotate settings)
pm3 set pm2-logrotate:max_size 20M
pm3 set pm2-logrotate:retain 15
pm3 set pm2-logrotate:compress true
```

### Save, Resurrect & Portable Backups
```bash
pm3 save                          # Writes ~/.pm2/dump.pm2 and rotates dump.pm2.bak
pm3 save --snapshot pre-upgrade   # Save a named snapshot inside ~/.pm2/backups/
pm3 resurrect                     # Restore from dump.pm2 (auto-fallback to dump.pm2.bak)

pm3 backup create                 # Export dump + module_conf + log tails to .pm3bak.gz
pm3 backup list                   # List local backup archives
pm3 backup restore <file.pm3bak.gz> --resurrect
```

### Static / SPA Server, Startup & Deploy
```bash
# Built-in HTTP/1.1 static & SPA server (optional Basic Auth)
pm3 serve ./dist 8080 --spa --name frontend

# Generate ecosystem template
pm3 init [full|simple|json|yaml|toml]

# Boot / logon startup service
pm3 startup systemd --user        # Linux rootless user service (no sudo needed)
sudo pm3 startup systemd -u $USER # Linux system-wide boot service
pm3 startup windows --user        # Windows logon startup task (no Admin needed)
pm3 unstartup [--user]

# SSH + Git deployment (PM2 deploy config format)
pm3 deploy ecosystem.config.js production setup
pm3 deploy ecosystem.config.js production

# Shell tab-completion (fish, zsh, bash, powershell)
pm3 completion fish > ~/.config/fish/completions/pm3.fish
pm3 completion powershell >> $PROFILE

# In-place GitHub self-update (does not conflict with PM2's `update` command)
pm3 self-update --check           # Check GitHub Releases for a newer version
pm3 self-update                   # Download, verify SHA-256, replace binary & reload daemon
```

---

## Full PM2 File Compatibility

PM3 uses `$PM2_HOME` (`~/.pm2` by default; set `$PM3_HOME` if you want an isolated directory):

- **Process dumps**: `~/.pm2/dump.pm2` and `~/.pm2/dump.pm2.bak` (automatic fallback if primary is missing/corrupt)
- **Logs**: `~/.pm2/logs/<name>-out.log`, `<name>-error.log`, and rotated `*.log.gz` archives
- **PIDs**: `~/.pm2/pids/<name>-<id>.pid`
- **Module config**: `~/.pm2/module_conf.json`
- **Ecosystem files**: `ecosystem.config.js`, `.cjs`, `.mjs`, `.json`, `.json5`, `.yaml`, `.yml`, `.toml`, `process.json`, `package.json`, `.env`

---

## Building from Source

Requires Rust `1.75+`:

```bash
git clone https://github.com/masoud92m/pm3.git
cd pm3
cargo test
cargo build --release
sudo ./install.sh
```

---

## Uninstall

```bash
# Linux / macOS
./uninstall.sh
```

```powershell
# Windows (PowerShell)
.\uninstall.ps1
```

*(Your `~/.pm2` dumps, backups, and log files are never deleted.)*

---

## License

[GPL-3.0](LICENSE)
