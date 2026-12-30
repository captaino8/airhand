//! 局域网共享：不经过服务器，在本机的私网地址上等控制端直接连接（见 `airhand_link::lan`）。默认关闭。
//!
//! 和经中转的被控端各跑各的。身份、配对都是单独的一份（[`Realm::Lan`]），第一次打开时才生成；
//! 关掉再打开、换端口时沿用同一个 [`DesktopGate`]，输错配对码的次数不会清零。

pub(crate) mod firewall;

use std::net::SocketAddr;
use std::sync::Arc;

use airhand_link::host::{HostCmd, HostEvents};
use airhand_link::{LinkConfig, ServerState};
use airhand_proto::signal::Reclaim;
use tokio::sync::{Notify, mpsc};
use tokio::task::JoinSet;
use tracing::{info, warn};

use super::gate::DesktopGate;
use super::{session, terminal};
use crate::config::Realm;
use crate::config::lan::{self, LanChange, LanSettings};
use crate::status::{LanStatus, StatusHub};

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum LanCmd {
    /// 打开、关掉、换端口。写进配置文件之后才生效，状态里的设置跟着变
    Change(LanChange),
    /// 为一个网络放行、撤销放行（只有 Windows 服务里的被控端理它）
    Firewall(firewall::Change),
    KickAll,
    NewPairing,
    ForgetPaired,
}

/// 第二项：监听的地址变了，防火墙规则要核对
struct Events(StatusHub, Arc<Notify>);

impl Events {
    fn update(&self, f: impl FnOnce(&mut LanStatus)) {
        self.0
            .send_modify(|s| f(s.host.lan.get_or_insert_default()));
    }
}

impl HostEvents for Events {
    fn lan_addresses(&self, addresses: Vec<SocketAddr>) {
        self.update(|l| l.addresses = addresses);
        self.1.notify_one();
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
    let changed = Arc::new(Notify::new());
    #[cfg(windows)]
    let (rules, _subscription) = if crate::winsvc::is_agent() {
        use crate::winsvc::firewall::{Firewall, subscribe};
        let rules: Box<dyn firewall::Rules> = Box::new(Firewall);
        (Some(rules), subscribe(changed.clone()))
    } else {
        (None, None)
    };
    #[cfg(not(windows))]
    let rules = None;
    run_with(hub, cmds, rules, changed, listen).await;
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
async fn run_with<L, F>(
    hub: StatusHub,
    mut cmds: mpsc::UnboundedReceiver<LanCmd>,
    rules: Option<Box<dyn firewall::Rules>>,
    changed: Arc<Notify>,
    listen: L,
) where
    L: Fn(u16, Arc<DesktopGate>, Arc<Events>, mpsc::UnboundedReceiver<HostCmd>) -> F,
    F: Future<Output = ()> + Send + 'static,
{
    let events = Arc::new(Events(hub.clone(), changed.clone()));
    let mut firewall = firewall::Firewall::new(rules, changed);
    let mut settings = tokio::task::spawn_blocking(lan::load)
        .await
        .unwrap_or_default();
    events.update(|l| l.settings = settings);
    let mut gate: Option<Arc<DesktopGate>> = None;
    loop {
        if !settings.enabled {
            tokio::select! {
                cmd = cmds.recv() => {
                    let Some(cmd) = cmd else { return };
                    if let Some(next) = handle(cmd, settings, gate.as_ref(), &events).await {
                        settings = next;
                    }
                }
                // 上次没撤掉的规则再试
                () = firewall.changed() => firewall.refresh(&hub, None).await,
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
        // 单独的任务：核对防火墙规则时监听不停下来等
        let mut host = JoinSet::new();
        host.spawn(listen(settings.port, gate.clone(), events.clone(), rx));
        settings = loop {
            tokio::select! {
                // 监听不起来（网卡、端口的问题它自己会再试）：等用户改设置
                Some(_) = host.join_next() => {
                    warn!("the LAN listener stopped");
                    // 出错退出时地址还留着：清掉，防火墙规则马上撤掉
                    events.lan_addresses(Vec::new());
                    events.offline();
                    firewall.refresh(&hub, None).await;
                }
                () = firewall.changed() => firewall.refresh(&hub, None).await,
                cmd = cmds.recv() => {
                    let Some(cmd) = cmd else { return };
                    match cmd {
                        LanCmd::KickAll => {
                            let _ = tx.send(HostCmd::KickAll);
                        }
                        LanCmd::Firewall(change) => firewall.refresh(&hub, Some(change)).await,
                        cmd => {
                            let next = handle(cmd, settings, Some(&gate), &events).await;
                            if let Some(next) = next {
                                let _ = tx.send(HostCmd::Stop);
                                while host.join_next().await.is_some() {}
                                // 不监听了：规则撤掉。换端口时等新端口监听起来再加
                                firewall.refresh(&hub, None).await;
                                break next;
                            }
                        }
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
                let new_code = cmd == LanCmd::NewPairing;
                let _ = tokio::task::spawn_blocking(move || {
                    if new_code {
                        gate.new_pairing_code();
                    } else {
                        gate.forget_paired();
                    }
                })
                .await;
            }
        }
        LanCmd::Firewall(_) | LanCmd::KickAll => {}
    }
    None
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;
    use std::time::Duration;

    use super::firewall::tests::{Fake, wifi};
    use super::firewall::{Change, Network, Rules};
    use super::*;
    use crate::status::{Controller, new_hub};

    struct Shared(Arc<Mutex<Fake>>);

    impl Rules for Shared {
        fn networks(&self) -> anyhow::Result<Vec<Network>> {
            self.0.lock().unwrap().networks()
        }
        fn remove(&mut self) -> anyhow::Result<()> {
            self.0.lock().unwrap().remove()
        }
        fn install(&mut self, network: &Network, port: u16) -> anyhow::Result<()> {
            self.0.lock().unwrap().install(network, port)
        }
        fn present(&self, network: &Network, port: u16) -> anyhow::Result<bool> {
            self.0.lock().unwrap().present(network, port)
        }
    }

    /// 不同意就没有规则；同意后跟着监听的端口，停止监听之后、网络变了就撤掉，不会自己加回来
    #[tokio::test(flavor = "multi_thread")]
    async fn the_firewall_rule_follows_the_listener_and_the_network() {
        let hub = new_hub();
        let (tx, rx) = mpsc::unbounded_channel();
        let changed = Arc::new(Notify::new());
        let fake = Arc::new(Mutex::new(Fake {
            network: Some(wifi()),
            ..Default::default()
        }));
        let rules = fake.clone();
        let task = tokio::spawn(run_with(
            hub.clone(),
            rx,
            Some(Box::new(Shared(fake.clone()))),
            changed.clone(),
            move |port, _, events: Arc<Events>, mut cmds| {
                let rules = rules.clone();
                async move {
                    // 换端口：旧端口的规则在新的监听之前就撤掉了
                    assert!(rules.lock().unwrap().installed.is_none());
                    events.lan_addresses(vec![SocketAddr::new(wifi().ip, port)]);
                    loop {
                        match cmds.recv().await {
                            Some(HostCmd::Stop) => break,
                            Some(HostCmd::KickAll) => panic!("the listener crashes"),
                            _ => {}
                        }
                    }
                    events.lan_addresses(Vec::new());
                }
            },
        ));
        let wait = async |what: &str, wanted: &dyn Fn(&LanStatus) -> bool| {
            let mut seen = hub.subscribe();
            let wait = seen.wait_for(|s| s.host.lan.as_ref().is_some_and(wanted));
            tokio::time::timeout(Duration::from_secs(10), wait)
                .await
                .unwrap_or_else(|_| panic!("{what}"))
                .unwrap()
                .host
                .lan
                .clone()
                .unwrap()
        };
        let set = |expected, replacement| {
            tx.send(LanCmd::Change(LanChange {
                expected,
                replacement,
            }))
            .unwrap()
        };
        let allowed = |port: u16| {
            move |l: &LanStatus| {
                let want = Some(SocketAddr::new(wifi().ip, port));
                l.firewall.as_ref().is_some_and(|f| f.allowed == want)
            }
        };
        let refused = |l: &LanStatus| {
            l.firewall.as_ref().is_some_and(|f| !f.networks.is_empty() && f.allowed.is_none())
        };
        let installed = || fake.lock().unwrap().installed.clone();

        let first = wait("loaded", &|_| true).await.settings;
        let on = LanSettings {
            enabled: true,
            port: 6000,
        };
        set(first, on);
        wait("networks listed", &refused).await;
        assert!(installed().is_none());

        let grant = |port| Change {
            expected: wifi(),
            port,
            allow: true,
        };
        tx.send(LanCmd::Firewall(grant(6000))).unwrap();
        wait("allowed", &allowed(6000)).await;
        assert_eq!(installed(), Some((wifi(), 6000)));

        let moved = LanSettings { port: 6001, ..on };
        set(on, moved);
        wait("moved", &allowed(6001)).await;
        assert_eq!(installed(), Some((wifi(), 6001)));

        // 换了网络：撤掉；换回来也不自己加回去
        fake.lock().unwrap().network = None;
        changed.notify_one();
        wait("revoked", &|l| l.firewall.as_ref().is_some_and(|f| f.networks.is_empty())).await;
        assert!(installed().is_none());
        fake.lock().unwrap().network = Some(wifi());
        changed.notify_one();
        wait("back", &refused).await;
        assert!(installed().is_none());

        // 监听意外退出，没来得及清掉地址
        tx.send(LanCmd::Firewall(grant(6001))).unwrap();
        wait("allowed again", &allowed(6001)).await;
        tx.send(LanCmd::KickAll).unwrap();
        wait("crashed", &|l| l.addresses.is_empty() && refused(l)).await;
        assert!(installed().is_none());

        // 关掉，再打开、放行，再关掉：撤掉，状态里也没有了
        let off = LanSettings {
            enabled: false,
            ..moved
        };
        set(moved, off);
        wait("off after the crash", &|l| l.settings == off && l.firewall.is_none()).await;
        set(off, moved);
        wait("listening again", &refused).await;
        tx.send(LanCmd::Firewall(grant(6001))).unwrap();
        wait("allowed after the crash", &allowed(6001)).await;
        set(moved, LanSettings::default());
        wait("off", &|l| !l.settings.enabled && l.firewall.is_none()).await;
        assert!(installed().is_none());
        drop(tx);
        task.await.unwrap();
    }

    /// 默认关闭，不监听、不生成身份；打开、换端口、关掉时监听和状态跟着变，配对码一直是同一个
    #[tokio::test(flavor = "multi_thread")]
    async fn sharing_is_off_until_enabled_and_keeps_its_pairing() {
        let hub = new_hub();
        let (tx, rx) = mpsc::unbounded_channel();
        let log = Arc::new(std::sync::Mutex::new(Vec::new()));
        let ports = log.clone();
        let task = tokio::spawn(run_with(hub.clone(), rx, None, Default::default(), move |port, _, _, mut cmds| {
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
