//! Ultra-fast native Rust CLI for LidKeep (~3–8 ms cold start, ~1.5 MB RSS).

use lidkeep_core::{display, l10n, power, proc, smc, state, CORE_VERSION};
use std::env;
use std::fs;
use std::process;

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let cmd = args.first().map(|s| s.as_str()).unwrap_or("status");

    match cmd {
        "version" | "-v" | "--version" => {
            println!("lidkeep {} (rust-core)", CORE_VERSION);
        }
        "status" => cmd_status(),
        "off" | "blackout" => cmd_blackout(),
        "on" | "restore" => cmd_restore(),
        "lid" => cmd_lid(),
        "battery" => cmd_battery(),
        "doctor" => cmd_doctor(),
        "help" | "-h" | "--help" => print_help(),
        other => {
            eprintln!("Unknown command: {}", other);
            print_help();
            process::exit(2);
        }
    }
}

fn cmd_status() {
    let dir = state::default_data_dir();
    let rt = state::load_runtime_state(&dir);
    let bat = power::battery_status();
    let lid = smc::lid_closed();
    let bright = display::get_brightness();
    let blacked_out = dir.join("brightness.state").exists();

    if l10n::is_zh() {
        println!("LidKeep {} (Rust 核心)", CORE_VERSION);
        println!("  屏幕状态: {}", if blacked_out { "已熄屏" } else { "正常亮屏" });
        if let Some(b) = bright {
            println!("  当前亮度: {:.0}%", b * 100.0);
        }
        println!("  合盖状态: {}", match lid { Some(true) => "已合盖", Some(false) => "已开盖", None => "不可检测" });
        println!("  合盖唤醒: {}", if rt.lid_awake { "开启" } else { "关闭" });
        if bat.percentage >= 0 {
            println!(
                "  电源状态: {} ({}%{})",
                if bat.on_ac == 1 { "外接电源" } else { "电池供电" },
                bat.percentage,
                if bat.is_charging == 1 { " 充电中" } else { "" }
            );
        }
    } else {
        println!("LidKeep {} (rust-core)", CORE_VERSION);
        println!("  Display:   {}", if blacked_out { "blacked out" } else { "active" });
        if let Some(b) = bright {
            println!("  Brightness:{:.0}%", b * 100.0);
        }
        println!("  Lid:       {}", match lid { Some(true) => "closed", Some(false) => "open", None => "unavailable" });
        println!("  Lid Awake: {}", if rt.lid_awake { "on" } else { "off" });
        if bat.percentage >= 0 {
            println!(
                "  Power:     {} ({}%{})",
                if bat.on_ac == 1 { "AC" } else { "Battery" },
                bat.percentage,
                if bat.is_charging == 1 { " charging" } else { "" }
            );
        }
    }
}

fn cmd_blackout() {
    let dir = state::default_data_dir();
    let _ = fs::create_dir_all(&dir);
    let state_file = dir.join("brightness.state");
    if let Some(cur) = display::get_brightness() {
        let _ = fs::write(&state_file, format!("{:.4}\n", cur.max(0.05)));
    }
    if display::set_brightness(0.0) {
        println!("{}", if l10n::is_zh() { "已熄屏" } else { "Display blacked out" });
    } else {
        eprintln!("{}", if l10n::is_zh() { "熄屏失败：DisplayServices 不可用" } else { "Failed: DisplayServices unavailable" });
        process::exit(1);
    }
}

fn cmd_restore() {
    let dir = state::default_data_dir();
    let state_file = dir.join("brightness.state");
    let target = fs::read_to_string(&state_file)
        .ok()
        .and_then(|s| s.trim().parse::<f32>().ok())
        .filter(|v| v.is_finite() && *v > 0.01)
        .unwrap_or(0.5);
    let _ = fs::remove_file(&state_file);
    if display::set_brightness(target) {
        println!("{}", if l10n::is_zh() { "已恢复屏幕亮度" } else { "Display restored" });
    } else {
        eprintln!("{}", if l10n::is_zh() { "恢复失败" } else { "Restore failed" });
        process::exit(1);
    }
}

fn cmd_lid() {
    match smc::lid_closed() {
        Some(true) => println!("closed"),
        Some(false) => println!("open"),
        None => println!("unavailable"),
    }
}

fn cmd_battery() {
    let b = power::battery_status();
    println!("percentage={} on_ac={} charging={}", b.percentage, b.on_ac, b.is_charging);
}

fn cmd_doctor() {
    let remote = proc::detect_remote_apps();
    let bat = power::battery_status();
    let lid = smc::lid_closed();
    println!("core_version: {}", CORE_VERSION);
    println!("smc_lid: {:?}", lid);
    println!("battery: {}% (ac={})", bat.percentage, bat.on_ac);
    println!("remote_apps: {}", if remote.is_empty() { "none".to_string() } else { remote.join(", ") });
}

fn print_help() {
    println!("lidkeep {} (rust-core)\n", CORE_VERSION);
    println!("Usage: lidkeep <command>");
    println!("  status    Show display, lid, power & runtime state");
    println!("  off       Black out built-in display immediately");
    println!("  on        Restore built-in display brightness");
    println!("  lid       Print SMC lid state (open/closed/unavailable)");
    println!("  battery   Print native IOPS battery status");
    println!("  doctor    Run fast in-process diagnostics");
    println!("  version   Show version");
}
