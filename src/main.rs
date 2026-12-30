fn main() {
    #[cfg(windows)]
    {
        pm3::win32::init_windows_console();
        pm3::self_update::cleanup_old_windows_exe();
    }

    let args: Vec<String> = std::env::args().skip(1).collect();
    if let Err(err) = pm3::cli::run_cli(args) {
        eprintln!("[PM3][ERROR] {err}");
        std::process::exit(1);
    }
}
