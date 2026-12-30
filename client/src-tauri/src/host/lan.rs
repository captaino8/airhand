//! 局域网共享：不经过服务器，在本机的私网地址上等控制端直接连接（见 `airhand_link::lan`）。默认关闭。
//!
//! 和经中转的被控端各跑各的。身份、配对都是单独的一份（[`Realm::Lan`]），第一次打开时才生成；
//! 关掉再打开、换端口时沿用同一个 [`DesktopGate`]，输错配对码的次数不会清零。

use std::net::SocketAddr;
use std::sync::Arc;

use airhand_link::host::{HostCmd, HostEvents};
use airhand_link::{LinkConfig, ServerState};
use airhand_proto::signal::Reclaim;
use tokio::sync::mpsc;
use tracing::{info, warn};

use super::gate::DesktopGate;
use super::{session, terminal};
use crate::config::Realm;
use crate::config::lan::{self, LanChange, LanSettings};
use crate::status::{LanStatus, StatusHub};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum LanCmd {
    /// 打开、关掉、换端口。写进配置文件之后才生效，状态里的设置跟着变
    Change(LanChange),
    KickAll,
    NewPairing,
    ForgetPaired,
}

struct Events(StatusHub);

impl Events {
    fn update(&self, f: impl FnOnce(&mut LanStatus)) {
        self.0
            .send_modify(|s| f(s.host.lan.get_or_insert_default()));
    }
}

impl HostEvents for Events {
    fn lan_addresses(&self, addresses: Vec<SocketAddr>) {
        self.update(|l| l.addresses = addresses);
    }

    fn server(&self, state: ServerState) {
        self.update(|l| l.state = state);
    }

    // 没有服务器，也就没有控制码
    async fn registered(&self, _: Reclaim, _: bool) {}
    async fn released(&self) {}

    // 列表里的编号是本机取的，由会话自己去掉（见 session::run）
    fn ended(&self, _: u64) {}

    fn offline(&self) {
        self.update(|l| l.state = ServerState::Connecting);
    }

    fn kicked(&self, _: HostCmd) {
        terminal::kill_from(true);
    }
}

pub(super) async fn run(hub: StatusHub, cmds: mpsc::UnboundedReceiver<LanCmd>) {
    run_with(hub, cmds, listen).await;
}

async fn listen(
    port: u16,
    gate: Arc<DesktopGate>,
    events: Arc<Events>,
    cmds: mpsc::UnboundedReceiver<HostCmd>,
) {
    let (name, os) = crate::sysinfo::host_identity();
    let link = Arc::new(LinkConfig::lan(port, name, os));
    let session = move |inc| {
        let gate = gate.clone();
        async move {
            let _ = session::run(inc, gate).await;
        }
    };
    airhand_link::host::run(link, false, None, events, session, cmds).await;
}

/// `listen`：开始监听，收到 [`HostCmd::Stop`] 后结束（测试里换掉，不在真的网络上开端口）
async fn run_with<L, F>(hub: StatusHub, mut cmds: mpsc::UnboundedReceiver<LanCmd>, listen: L)
where
    L: Fn(u16, Arc<DesktopGate>, Arc<Events>, mpsc::UnboundedReceiver<HostCmd>) -> F,
    F: Future<Output = ()>,
{
    let events = Arc::new(Events(hub.clone()));
    let mut settings = tokio::task::spawn_blocking(lan::load)
        .await
        .unwrap_or_default();
    events.update(|l| l.settings = settings);
    let mut gate: Option<Arc<DesktopGate>> = None;
    loop {
        if !settings.enabled {
            let Some(cmd) = cmds.recv().await else { return };
            if let Some(next) = handle(cmd, settings, gate.as_ref(), &events).await {
                settings = next;
            }
            continue;
        }
        let gate = match &gate {
            Some(gate) => gate.clone(),
            None => {
                let hub = hub.clone();
                let load = move || DesktopGate::load(hub, Realm::Lan);
                let Ok(loaded) = tokio::task::spawn_blocking(load).await else {
                    return;
                };
                gate.insert(loaded).clone()
            }
        };
        info!(port = settings.port, "sharing this computer on the LAN");
        let (tx, rx) = mpsc::unbounded_channel();
        let host = listen(settings.port, gate.clone(), events.clone(), rx);
        tokio::pin!(host);
        let mut listening = true;
        settings = loop {
            tokio::select! {
                // 监听不起来（网卡、端口的问题它自己会再试）：等用户改设置
                () = &mut host, if listening => {
                    warn!("the LAN listener stopped");
                    listening = false;
                }
                cmd = cmds.recv() => {
                    let Some(cmd) = cmd else { return };
                    if cmd == LanCmd::KickAll {
                        let _ = tx.send(HostCmd::KickAll);
                    } else if let Some(next) = handle(cmd, settings, Some(&gate), &events).await {
                        let _ = tx.send(HostCmd::Stop);
                        if listening {
                            host.await;
                        }
                        break next;
                    }
                }
            }
        };
    }
}

/// 返回换成了的设置（没有变时为 `None`）
async fn handle(
    cmd: LanCmd,
    current: LanSettings,
    gate: Option<&Arc<DesktopGate>>,
    events: &Events,
) -> Option<LanSettings> {
    match cmd {
        LanCmd::Change(change) => {
            if change.expected != current || change.replacement == current {
                return None;
            }
            // 要写文件
            match tokio::task::spawn_blocking(move || lan::save(change)).await {
                Ok(Ok(())) => {
                    events.update(|l| l.settings = change.replacement);
                    return Some(change.replacement);
                }
                Ok(Err(e)) => warn!("can't change LAN sharing: {e:#}"),
                Err(e) => warn!("can't change LAN sharing: {e}"),
            }
        }
        LanCmd::NewPairing | LanCmd::ForgetPaired => {
            if let Some(gate) = gate.cloned() {
                let _ = tokio::task::spawn_blocking(move || match cmd {
                    LanCmd::NewPairing => gate.new_pairing_code(),
                    _ => gate.forget_paired(),
                })
                .await;
            }
        }
        LanCmd::KickAll => {}
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::status::{Controller, new_hub};

    /// 默认关闭，不监听、不生成身份；打开、换端口、关掉时监听和状态跟着变，配对码一直是同一个
    #[tokio::test(flavor = "multi_thread")]
    async fn sharing_is_off_until_enabled_and_keeps_its_pairing() {
        let hub = new_hub();
        let (tx, rx) = mpsc::unbounded_channel();
        let log = Arc::new(std::sync::Mutex::new(Vec::new()));
        let ports = log.clone();
        let task = tokio::spawn(run_with(hub.clone(), rx, move |port, _, _, mut cmds| {
            let ports = ports.clone();
            async move {
                ports.lock().unwrap().push((port, true));
                while cmds.recv().await != Some(HostCmd::Stop) {}
                ports.lock().unwrap().push((port, false));
            }
        }));
        let mut seen = hub.subscribe();
        let mut wait = async |settings: LanSettings| {
            let wanted = |s: &crate::status::AppStatus| {
                s.host.lan.as_ref().is_some_and(|l| {
                    l.settings == settings && (!settings.enabled || l.pairing.is_some())
                })
            };
            let wait = seen.wait_for(wanted);
            tokio::time::timeout(std::time::Duration::from_secs(10), wait)
                .await
                .unwrap()
                .unwrap()
                .host
                .lan
                .clone()
                .unwrap()
        };
        let off = LanSettings::default();
        let first = wait(off).await;
        assert!(!first.settings.enabled && first.pairing.is_none() && first.addresses.is_empty());

        let change = |expected, replacement| {
            tx.send(LanCmd::Change(LanChange {
                expected,
                replacement,
            }))
            .unwrap()
        };
        let on = LanSettings {
            enabled: true,
            port: 5000,
        };
        change(on, off); // 过时的：不理
        change(off, on);
        let code = wait(on).await.pairing;
        let moved = LanSettings {
            port: 5001,
            ..on
        };
        change(on, moved);
        assert_eq!(wait(moved).await.pairing, code);
        let stopped = LanSettings {
            enabled: false,
            ..moved
        };
        change(moved, stopped);
        wait(stopped).await;
        change(stopped, moved);
        assert_eq!(wait(moved).await.pairing, code);
        tx.send(LanCmd::NewPairing).unwrap();
        change(moved, stopped);
        assert_ne!(wait(stopped).await.pairing, code);
        drop(tx);
        task.await.unwrap();
        let listened = log.lock().unwrap().clone();
        assert_eq!(
            listened,
            [(5000, true), (5000, false), (5001, true), (5001, false), (5001, true), (5001, false)]
        );
    }

    /// 和服务器的连接断了只去掉经中转的控制端
    #[tokio::test]
    async fn losing_the_server_keeps_lan_controllers() {
        let hub = new_hub();
        for (session_id, lan) in [(1, false), (2, true)] {
            hub.send_modify(|s| {
                s.host.controllers.push(Controller {
                    session_id,
                    peer: airhand_proto::signal::Peer {
                        name: String::new(),
                        ip: "192.168.1.2".parse().unwrap(),
                    },
                    safety: None,
                    terminal: false,
                    application: false,
                    extension: false,
                    view_only: false,
                    lan,
                });
            });
        }
        super::super::TrayStatus {
            hub: hub.clone(),
            gate: DesktopGate::load(hub.clone(), Realm::Relay),
            code: Default::default(),
        }
        .offline();
        let left = |hub: &StatusHub| {
            let st = hub.borrow();
            st.host.controllers.iter().map(|c| c.session_id).collect::<Vec<_>>()
        };
        assert_eq!(left(&hub), [2]);
        DesktopGate::load(hub.clone(), Realm::Relay).ended(2);
        assert!(left(&hub).is_empty());
    }
}
