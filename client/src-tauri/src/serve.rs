//! `airhand --serve`（Linux）：在终端的前台只运行被控端，没有窗口、WebView 和托盘。
//!
//! 给没有显示器的电脑用（见 linux/airhand-headless.sh，它先准备好一个独立的虚拟桌面）。用的是同一份 config.toml：
//! 控制码、配对、账号和各项设置都和图形界面里的一样，所以同一个用户不能同时运行两个（单实例）。
//! 控制码和配对码只在本机用户输入 `codes` 时显示，不进日志。

use crate::status::{AppStatus, HostStatus};
use airhand_link::ServerState;

#[derive(Debug, PartialEq, Eq)]
enum Command {
    Codes,
    NewPairing,
    NewLanPairing,
    Disconnect,
    AllowWlr,
    Quit,
    Help,
}

fn parse(line: &str) -> Command {
    match line.trim() {
        "codes" => Command::Codes,
        "new-pairing" => Command::NewPairing,
        "new-lan-pairing" => Command::NewLanPairing,
        "disconnect" => Command::Disconnect,
        "allow-wlr" => Command::AllowWlr,
        "quit" | "exit" => Command::Quit,
        _ => Command::Help,
    }
}

fn help() -> String {
    tr!(
        "命令：codes 显示控制码和配对码，new-pairing 更换配对码，new-lan-pairing 更换局域网共享的配对码，disconnect 断开所有控制端，quit（或 Ctrl+C）退出",
        "Commands: codes (show the control and pairing codes), new-pairing (change the pairing code), new-lan-pairing (change the LAN sharing pairing code), disconnect (disconnect all controllers), quit (or Ctrl+C)"
    )
}

/// 控制端的名称是对方给的：不能让它带控制字符改写终端
fn plain(name: &str) -> String {
    name.chars().filter(|c| !c.is_control()).take(64).collect()
}

fn codes(h: &HostStatus) -> String {
    let code = match (&h.server, h.code) {
        (ServerState::Connected, Some(code)) => airhand_proto::format_code(code),
        _ => tr!("未连接服务器", "not connected to the server"),
    };
    let pairing = match &h.pairing {
        Some(_) if h.pairing_locked => {
            tr!("已暂停，输入 new-pairing 更换", "paused, type new-pairing")
        }
        Some(p) => p.clone(),
        None => "—".into(),
    };
    let mut text = tr!(
        "控制码：{code}   配对码：{pairing}",
        "Control code: {code}   Pairing code: {pairing}"
    );
    // 局域网共享的配对码是另一个（见 host::lan）。在图形界面或 config.toml 里打开
    if let Some(lan) = h.lan.as_ref().filter(|l| l.settings.enabled) {
        let addresses = if lan.addresses.is_empty() {
            tr!("没有在监听", "not listening")
        } else {
            let list: Vec<_> = lan.addresses.iter().map(ToString::to_string).collect();
            list.join("  ")
        };
        let pairing = match &lan.pairing {
            Some(_) if lan.pairing_locked => {
                tr!("已暂停，输入 new-lan-pairing 更换", "paused, type new-lan-pairing")
            }
            Some(p) => p.clone(),
            None => "—".into(),
        };
        text.push('\n');
        text.push_str(&tr!(
            "局域网地址：{addresses}   局域网配对码：{pairing}",
            "LAN address: {addresses}   LAN pairing code: {pairing}"
        ));
    }
    text
}

/// 状态变了之后要告诉本机用户的。不含控制码和配对码
fn changes(before: &HostStatus, now: &HostStatus) -> Vec<String> {
    let mut lines = Vec::new();
    let online = |h: &HostStatus| h.server == ServerState::Connected && h.code.is_some();
    match (online(before), online(now)) {
        (false, true) => lines.push(tr!(
            "已连接服务器，可以被控制。输入 codes 查看控制码和配对码",
            "Connected to the server and ready. Type codes to see the control and pairing codes"
        )),
        (true, false) => lines.push(tr!(
            "与服务器的连接断开，正在重试",
            "Lost the connection to the server, retrying"
        )),
        _ => {}
    }
    if now.pairing_locked && !before.pairing_locked {
        lines.push(tr!(
            "配对码连续输错，配对已暂停。输入 new-pairing 更换配对码后恢复",
            "Pairing is paused after several failed attempts. Type new-pairing to change the code and resume"
        ));
    }
    let lan_locked = |h: &HostStatus| h.lan.as_ref().is_some_and(|l| l.pairing_locked);
    if lan_locked(now) && !lan_locked(before) {
        lines.push(tr!(
            "局域网配对码连续输错，局域网配对已暂停。输入 new-lan-pairing 更换后恢复",
            "LAN pairing is paused after several failed attempts. Type new-lan-pairing to change the code and resume"
        ));
    }
    if now.paired > before.paired {
        let n = now.paired;
        lines.push(tr!(
            "配对成功，共 {n} 个已配对的控制端",
            "Paired. {n} controllers are paired now"
        ));
    }
    let has = |h: &HostStatus, id| h.controllers.iter().any(|c| c.session_id == id);
    for c in &now.controllers {
        if !has(before, c.session_id) {
            let (name, ip) = (plain(&c.peer.name), c.peer.ip);
            lines.push(if c.view_only {
                tr!("{name}（{ip}）开始观看", "{name} ({ip}) is viewing this desktop")
            } else {
                tr!("{name}（{ip}）已连接", "{name} ({ip}) connected")
            });
        }
    }
    for c in &before.controllers {
        if !has(now, c.session_id) {
            let name = plain(&c.peer.name);
            lines.push(tr!("{name} 已断开", "{name} disconnected"));
        }
    }
    lines
}

/// 被控端以外的状态变化（更新等）不用显示
fn report(before: &mut HostStatus, now: &AppStatus) {
    for line in changes(before, &now.host) {
        println!("{line}");
    }
    before.clone_from(&now.host);
}

#[cfg(target_os = "linux")]
pub use foreground::run;

#[cfg(target_os = "linux")]
mod foreground {
    use std::io::IsTerminal;
    use std::sync::Arc;
    use std::time::Duration;

    use anyhow::{Context, Result, ensure};
    use tokio::signal::unix::{SignalKind, signal};
    use tokio::sync::mpsc;
    use tracing::warn;

    use super::*;
    use crate::host::{self, HostCmd, HostCode, HostService};
    use crate::{clipfiles, config, custom, ephemeral, single_instance, status};

    pub fn run() -> Result<()> {
        ensure!(
            std::io::stdin().is_terminal() && std::io::stdout().is_terminal(),
            "airhand --serve needs an interactive terminal"
        );
        crate::init_logging("warn");
        let instance = single_instance::acquire(false).context(
            "Airhand is already running for this user. Quit it before starting a foreground host",
        )?;
        // 会改环境变量：在启动任何线程之前
        ephemeral::sweep_stale();
        ephemeral::isolate_caches();
        clipfiles::linux::sweep_stale();
        if let Err(e) = config::ensure_file() {
            warn!("can't create the configuration file: {e:#}");
        }
        config::keep_file();
        instance.on_activate(|| {
            println!(
                "{}",
                tr!(
                    "Airhand 正在这个终端里运行，没有打开窗口。要使用窗口请先输入 quit",
                    "Airhand is running in this terminal, so no window was opened. Type quit first to use the app"
                )
            );
        });
        let result = tauri::async_runtime::block_on(serve());
        // 和图形界面退出时一样的顺序（见 crate::run 的 RunEvent::Exit）
        host::ending::shutdown();
        host::virtual_display::shutdown();
        if let Err(e) = host::mic::shutdown() {
            warn!("stopping the virtual microphone: {e}");
        }
        clipfiles::linux::shutdown();
        ephemeral::remove_with_retry(&ephemeral::process_dir(), Duration::from_secs(1));
        result
    }

    async fn serve() -> Result<()> {
        let mut term = signal(SignalKind::terminate())?;
        let mut hup = signal(SignalKind::hangup())?;
        let mut int = signal(SignalKind::interrupt())?;
        let mut pairing = host::gate::watch_pairing();
        let hub = status::new_hub();
        let mut updates = hub.subscribe();
        let host = HostService::start(hub.clone(), HostCode::default());
        // 账号：上报在线状态、同账号设备免配对、远程断开；局域网里的发现。和图形界面里一样
        let kick = host.commands();
        custom::account::start_background_sync(
            hub.clone(),
            Arc::new(move || {
                let _ = kick.send(HostCmd::KickAll);
            }),
            Arc::new(|_| {}),
        );
        custom::lan_discovery::start(hub.clone());

        let (send, mut lines) = mpsc::channel(4);
        std::thread::Builder::new()
            .name("airhand-serve-input".into())
            .spawn(move || {
                for line in std::io::stdin().lines() {
                    let Ok(line) = line else { break };
                    if send.blocking_send(line).is_err() {
                        break;
                    }
                }
            })?;
        println!("{}", help());
        let wayland = host::wayland::active();
        if wayland {
            println!(
                "{}",
                tr!(
                    "Wayland：输入 allow-wlr 后，通过认证的控制端无需本机确认即可查看所有屏幕并操作键鼠，仅本次运行有效",
                    "Wayland: type allow-wlr to let authenticated controllers see ALL screens and use the keyboard and mouse without a local prompt, for this run only"
                )
            );
        }
        let mut shown = HostStatus::default();
        report(&mut shown, &updates.borrow_and_update().clone());
        loop {
            tokio::select! {
                _ = term.recv() => break,
                _ = hup.recv() => break,
                _ = int.recv() => break,
                Ok(()) = updates.changed() => {
                    let now = updates.borrow_and_update().clone();
                    report(&mut shown, &now);
                }
                Some(()) = pairing.recv() => println!("{}", tr!(
                    "有控制端正在请求配对。不是你的话，输入 new-pairing 更换配对码",
                    "A controller is asking to pair. If that isn't you, type new-pairing to change the code"
                )),
                line = lines.recv() => {
                    // 终端关掉了
                    let Some(line) = line else { break };
                    match parse(&line) {
                        Command::Quit => break,
                        Command::Codes => println!("{}", codes(&hub.borrow().host)),
                        Command::Disconnect => host.send(HostCmd::KickAll),
                        Command::NewPairing => {
                            let gate = host.gate().clone();
                            // 要写配置文件
                            let _ = tokio::task::spawn_blocking(move || gate.new_pairing_code()).await;
                            println!("{}", codes(&hub.borrow().host));
                        }
                        Command::NewLanPairing => {
                            let _ = host.lan().send(host::LanCmd::NewPairing);
                            println!("{}", tr!(
                                "局域网共享打开着时配对码会更换，输入 codes 查看",
                                "The LAN pairing code changes if LAN sharing is on. Type codes to see it"
                            ));
                        }
                        Command::AllowWlr if wayland => {
                            config::wayland::allow_wlr_for_this_run();
                            println!("{}", tr!(
                                "新的连接将使用原生 wlr，直到退出。保存的设置没有改变",
                                "New connections use native wlr until you quit. The saved setting is unchanged"
                            ));
                        }
                        Command::AllowWlr | Command::Help => println!("{}", help()),
                    }
                }
            }
        }
        drop(host);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::status::Controller;

    fn controller(id: u64, name: &str) -> Controller {
        Controller {
            session_id: id,
            peer: airhand_proto::signal::Peer {
                name: name.into(),
                ip: [192, 0, 2, 7].into(),
            },
            safety: None,
            terminal: false,
            application: false,
            extension: false,
            view_only: false,
            lan: false,
        }
    }

    #[test]
    fn only_exact_commands_do_something() {
        assert_eq!(parse(" quit \n"), Command::Quit);
        assert_eq!(parse("codes"), Command::Codes);
        assert_eq!(parse("new-pairing"), Command::NewPairing);
        assert_eq!(parse("new-lan-pairing"), Command::NewLanPairing);
        assert_eq!(parse("disconnect"), Command::Disconnect);
        assert_eq!(parse("allow-wlr"), Command::AllowWlr);
        for line in ["", "QUIT", "allow-wlr please", "allow", "quit now"] {
            assert_eq!(parse(line), Command::Help, "{line}");
        }
    }

    #[test]
    fn codes_are_only_shown_on_request() {
        let before = HostStatus::default();
        let mut now = HostStatus {
            server: ServerState::Connected,
            code: Some(123456),
            pairing: Some("654321".into()),
            ..Default::default()
        };
        let text = changes(&before, &now).join("\n");
        assert!(!text.is_empty() && !text.contains("654321"));
        assert!(!text.contains(&airhand_proto::format_code(123456)));
        assert!(codes(&now).contains("654321"));
        assert!(codes(&now).contains(&airhand_proto::format_code(123456)));
        now.pairing_locked = true;
        assert!(!codes(&now).contains("654321") && codes(&now).contains("new-pairing"));
        assert!(!codes(&before).contains(&airhand_proto::format_code(0)));
    }

    #[test]
    fn lan_codes_are_shown_only_while_sharing_and_on_request() {
        let mut lan = crate::status::LanStatus {
            addresses: vec!["192.168.1.20:4434".parse().unwrap()],
            pairing: Some("112233".into()),
            ..Default::default()
        };
        let before = HostStatus::default();
        let with = |lan: &crate::status::LanStatus| HostStatus {
            lan: Some(lan.clone()),
            ..Default::default()
        };
        assert!(!codes(&with(&lan)).contains("112233"));
        lan.settings.enabled = true;
        let text = codes(&with(&lan));
        assert!(text.contains("112233") && text.contains("192.168.1.20:4434"));
        assert!(!changes(&before, &with(&lan)).concat().contains("112233"));
        lan.pairing_locked = true;
        assert!(!codes(&with(&lan)).contains("112233"));
        assert!(changes(&before, &with(&lan)).concat().contains("new-lan-pairing"));
    }

    #[test]
    fn reports_pairing_and_controllers_once_without_terminal_escapes() {
        let before = HostStatus::default();
        let mut now = before.clone();
        now.paired = 1;
        now.controllers = vec![controller(1, "PC\x1b[2J\r\n\u{9b}1A")];
        let lines = changes(&before, &now);
        assert_eq!(lines.len(), 2);
        assert!(lines[1].contains("PC[2J") && lines[1].contains("192.0.2.7"));
        assert!(!lines.concat().chars().any(char::is_control));
        assert!(changes(&now, &now).is_empty());
        let mut locked = before.clone();
        locked.pairing_locked = true;
        assert!(changes(&now, &locked).concat().contains("new-pairing"));
        assert_eq!(changes(&now, &before).len(), 1);
    }
}
