//! 局域网共享的 Windows 防火墙规则：用户在设置里同意之后，只为一个网络放行一条入站 UDP。
//!
//! 只有服务里的被控端写规则（没有管理员权限的写不了），和打开、关掉、换端口在同一个循环里依次做
//! （见 [`super::run_with`]）。网络类型（"公用"）不是网络的身份：两个不相干的 Wi-Fi 可能给本机同样的地址和网段，
//! 所以网络一变就撤掉规则，要重新同意。这里是和系统无关的部分，读写系统的在 `winsvc::firewall`。
#![cfg_attr(not(windows), allow(dead_code))]

use std::net::{IpAddr, SocketAddr};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use anyhow::Result;
use serde::{Deserialize, Serialize};
use tokio::sync::Notify;
use tokio::time::{Interval, MissedTickBehavior};
use tracing::warn;

use crate::status::StatusHub;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Profile {
    Public,
    Private,
    Domain,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Policy {
    Enabled,
    Disabled,
    Restricted,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Network {
    /// 网卡、网络、连接在系统里的 GUID。只凭名字、地址、网络类型不能沿用之前的同意
    pub(crate) identity: String,
    pub name: String,
    pub interface: String,
    pub ip: IpAddr,
    pub subnet: String,
    pub profile: Profile,
    pub policy: Policy,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Status {
    pub networks: Vec<Network>,
    pub allowed: Option<SocketAddr>,
    pub failed: bool,
}

/// 托盘交回用户看到的网络，不是规则或命令行：服务重新读一遍系统的网络，程序和端口用自己的
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Change {
    pub expected: Network,
    pub port: u16,
    pub allow: bool,
}

/// 系统的防火墙和网络（Windows：`winsvc::firewall`）
pub(crate) trait Rules: Send {
    fn networks(&self) -> Result<Vec<Network>>;
    fn remove(&mut self) -> Result<()>;
    fn install(&mut self, network: &Network, port: u16) -> Result<()>;
    fn present(&self, network: &Network, port: u16) -> Result<bool>;
}

/// 允许的来源：正好是这块网卡所在的私网网段。不用 LocalSubnet（包括别的网卡）、通配符，也不猜 /24
pub(crate) fn subnet(ip: IpAddr, prefix: u8) -> Option<String> {
    let base = match ip {
        IpAddr::V4(ip) if ip.is_private() => {
            let min = match ip.octets()[0] {
                10 => 8,
                172 => 12,
                _ => 16,
            };
            if !(min..32).contains(&prefix) {
                return None;
            }
            IpAddr::V4((ip.to_bits() & (u32::MAX << (32 - prefix))).into())
        }
        IpAddr::V6(ip) if ip.is_unique_local() && (7..128).contains(&prefix) => {
            IpAddr::V6((ip.to_bits() & (u128::MAX << (128 - prefix))).into())
        }
        _ => return None,
    };
    Some(format!("{base}/{prefix}"))
}

/// 同意只记在内存里，不用到以后的网络上。换端口时，还是同一个网络才沿用
#[derive(Default)]
struct Manager {
    approved: Option<Network>,
    installed: Option<SocketAddr>,
    retry_cleanup: bool,
}

impl Manager {
    fn reconcile(
        &mut self,
        networks: &[Network],
        bound: &[SocketAddr],
        change: Option<&Change>,
    ) -> bool {
        if self.approved.as_ref().is_some_and(|n| {
            !networks.contains(n) || (!bound.is_empty() && !bound.iter().any(|a| a.ip() == n.ip))
        }) {
            self.approved = None;
            // 地址、端口一样的另一个网络也不能沿用，同时来的修改也不接受
            return change.is_none();
        }
        let Some(change) = change else { return true };
        if !change.allow {
            if self.approved.as_ref() != Some(&change.expected)
                || self.installed != Some(SocketAddr::new(change.expected.ip, change.port))
            {
                return false;
            }
            self.approved = None;
            return true;
        }
        let Some(current) = networks.iter().find(|n| **n == change.expected) else {
            return false;
        };
        if current.policy != Policy::Enabled
            || self.approved.is_some()
            || !bound.contains(&SocketAddr::new(current.ip, change.port))
        {
            return false;
        }
        self.approved = Some(current.clone());
        true
    }

    fn sync(
        &mut self,
        rules: &mut dyn Rules,
        enabled: bool,
        bound: &[SocketAddr],
        change: Option<&Change>,
        status: &mut Status,
    ) -> Result<bool> {
        if enabled {
            status.networks = rules.networks()?;
        }
        let accepted = self.reconcile(&status.networks, bound, change);
        let target = self
            .approved
            .as_ref()
            .and_then(|n| bound.iter().find(|a| a.ip() == n.ip).copied());
        if self.installed != target || self.retry_cleanup {
            rules.remove()?;
            self.retry_cleanup = false;
            self.installed = None;
            if let (Some(network), Some(addr)) = (&self.approved, target) {
                rules.install(network, addr.port())?;
                self.installed = Some(addr);
            }
        } else if let (Some(network), Some(addr)) = (&self.approved, target)
            && !rules.present(network, addr.port())?
        {
            // 管理员删掉、停用了这条规则：不再加回去
            self.approved = None;
            self.installed = None;
            rules.remove()?;
        }
        status.allowed = self.installed;
        Ok(accepted)
    }

    fn update(
        &mut self,
        rules: &mut dyn Rules,
        enabled: bool,
        bound: &[SocketAddr],
        change: Option<&Change>,
    ) -> (Option<Status>, Result<bool>) {
        let mut status = Status::default();
        let result = self.sync(rules, enabled, bound, change, &mut status);
        if let Err(e) = &result {
            // 读不到网络时不能让旧的规则留着
            warn!("can't update the LAN firewall rule: {e:#}");
            self.approved = None;
            self.installed = None;
            self.retry_cleanup = rules.remove().is_err();
            status.failed = true;
        }
        ((enabled || status.failed).then_some(status), result)
    }
}

/// 在 [`super::run_with`] 的循环里用。`backend` 为 `None`：这里不管防火墙，什么都不做
pub(super) struct Firewall {
    backend: Option<Arc<Mutex<Backend>>>,
    changed: Arc<Notify>,
    /// 策略被改了、漏掉的网络变化
    tick: Interval,
}

struct Backend {
    manager: Manager,
    rules: Box<dyn Rules>,
}

impl Firewall {
    /// `changed`：监听的地址或者系统的网络变了
    pub(super) fn new(rules: Option<Box<dyn Rules>>, changed: Arc<Notify>) -> Self {
        let mut tick = tokio::time::interval(Duration::from_secs(5));
        tick.set_missed_tick_behavior(MissedTickBehavior::Skip);
        Self {
            backend: rules.map(|rules| {
                Arc::new(Mutex::new(Backend {
                    manager: Manager::default(),
                    rules,
                }))
            }),
            changed,
            tick,
        }
    }

    /// 等到该核对规则的时候
    pub(super) async fn changed(&mut self) {
        if self.backend.is_none() {
            return std::future::pending().await;
        }
        tokio::select! {
            () = self.changed.notified() => {}
            _ = self.tick.tick() => {}
        }
    }

    /// 按现在的设置、监听的地址、系统的网络核对规则，结果写进状态。没有 `change` 时只会保持或撤掉已经同意的
    pub(super) async fn refresh(&self, hub: &StatusHub, change: Option<Change>) {
        let Some(backend) = self.backend.clone() else {
            return;
        };
        let (enabled, bound) = {
            let st = hub.borrow();
            let Some(lan) = &st.host.lan else { return };
            if !lan.settings.enabled && lan.firewall.is_none() {
                return;
            }
            (lan.settings.enabled, lan.addresses.clone())
        };
        let work = tokio::task::spawn_blocking(move || {
            let mut backend = backend.lock().unwrap_or_else(PoisonError::into_inner);
            let Backend { manager, rules } = &mut *backend;
            manager.update(rules.as_mut(), enabled, &bound, change.as_ref())
        });
        let status = match work.await {
            Ok((status, result)) => {
                if matches!(result, Ok(false)) {
                    warn!("the LAN network or listener changed, not changing the firewall");
                }
                status
            }
            Err(e) => {
                warn!("the LAN firewall worker stopped: {e}");
                Some(Status {
                    failed: true,
                    ..Status::default()
                })
            }
        };
        hub.send_if_modified(|s| {
            let Some(lan) = s.host.lan.as_mut().filter(|l| l.firewall != status) else {
                return false;
            };
            lan.firewall = status;
            true
        });
    }
}

#[cfg(test)]
pub(super) mod tests;
