//! Cross-platform host laptop battery reader for low-battery warnings (<15%).
//!
//! Returns `None` on desktops without a battery (Mac Mini, desktop PCs) so no false warnings appear.

/// Returns `Some((percent 0..=100, charging))` on laptops, or `None` if no battery is present.
pub fn read_battery() -> Option<(u8, bool)> {
    #[cfg(target_os = "macos")]
    {
        read_macos()
    }
    #[cfg(windows)]
    {
        read_windows()
    }
    #[cfg(target_os = "linux")]
    {
        read_linux()
    }
    #[cfg(not(any(target_os = "macos", windows, target_os = "linux")))]
    {
        None
    }
}

#[cfg(target_os = "macos")]
fn read_macos() -> Option<(u8, bool)> {
    let out = std::process::Command::new("/usr/bin/pmset")
        .args(["-g", "batt"])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    parse_pmset(&String::from_utf8_lossy(&out.stdout))
}

fn parse_pmset(text: &str) -> Option<(u8, bool)> {
    let ac_power = text.contains("'AC Power'");
    for line in text.lines() {
        if !line.contains("InternalBattery") {
            continue;
        }
        let pct_pos = line.find('%')?;
        let prefix = &line[..pct_pos];
        let digits: String = prefix
            .chars()
            .rev()
            .take_while(|c| c.is_ascii_digit())
            .collect::<String>()
            .chars()
            .rev()
            .collect();
        let percent: u8 = digits.parse().ok()?;
        let charging = ac_power
            || (line.contains("charging") && !line.contains("discharging"))
            || line.contains("charged");
        return Some((percent.min(100), charging));
    }
    None
}

#[cfg(windows)]
fn read_windows() -> Option<(u8, bool)> {
    use windows::Win32::System::Power::{GetSystemPowerStatus, SYSTEM_POWER_STATUS};
    let mut st = SYSTEM_POWER_STATUS::default();
    unsafe { GetSystemPowerStatus(&mut st).ok()? };
    // BatteryFlag 128 = No system battery; BatteryLifePercent 255 = Unknown.
    if (st.BatteryFlag & 128) != 0 || st.BatteryLifePercent > 100 {
        return None;
    }
    let charging = st.ACLineStatus == 1 || (st.BatteryFlag & 8) != 0;
    Some((st.BatteryLifePercent, charging))
}

#[cfg(target_os = "linux")]
fn read_linux() -> Option<(u8, bool)> {
    let entries = std::fs::read_dir("/sys/class/power_supply").ok()?;
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if !name.starts_with("BAT") {
            continue;
        }
        let cap: u8 = std::fs::read_to_string(entry.path().join("capacity"))
            .ok()?
            .trim()
            .parse()
            .ok()?;
        let status = std::fs::read_to_string(entry.path().join("status"))
            .unwrap_or_default()
            .trim()
            .to_ascii_lowercase();
        let charging = matches!(status.as_str(), "charging" | "full");
        return Some((cap.min(100), charging));
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_macos_pmset_laptop_and_desktop_outputs() {
        let low = "Now drawing from 'Battery Power'\n -InternalBattery-0 (id=123)\t12%; discharging; 0:38 remaining present: true\n";
        assert_eq!(parse_pmset(low), Some((12, false)));

        let ac = "Now drawing from 'AC Power'\n -InternalBattery-0 (id=123)\t88%; charging; 0:20 remaining present: true\n";
        assert_eq!(parse_pmset(ac), Some((88, true)));

        let mac_mini = "Now drawing from 'AC Power'\n";
        assert_eq!(parse_pmset(mac_mini), None);
    }
}
