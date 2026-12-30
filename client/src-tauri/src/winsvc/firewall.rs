//! 局域网共享的防火墙规则：读系统的网络（Network List Manager），写 Windows 防火墙（COM）。
//! 什么时候放行、撤掉见 `host::lan::firewall`。不运行命令，不改网络类型，不给整个程序放行，不用别人给的路径。
use std::mem::ManuallyDrop;

use windows::Networking::Connectivity::{NetworkInformation, NetworkStatusChangedEventHandler};
use windows::Win32::Foundation::{
    ERROR_FILE_NOT_FOUND, RPC_E_CHANGED_MODE, VARIANT_FALSE, VARIANT_TRUE,
};
use windows::Win32::NetworkManagement::WindowsFirewall::*;
use windows::Win32::Networking::NetworkListManager::*;
use windows::Win32::System::Com::{
    CLSCTX_ALL, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx,
    CoUninitialize,
};
use windows::Win32::System::Ole::{
    SafeArrayCreateVector, SafeArrayGetDim, SafeArrayGetElement, SafeArrayGetLBound,
    SafeArrayGetUBound, SafeArrayPutElement,
};
use windows::Win32::System::Variant::{
    VARIANT, VARIANT_0, VARIANT_0_0, VARIANT_0_0_0, VT_ARRAY, VT_VARIANT,
};
use windows::core::BSTR;
use anyhow::{Context, Result, ensure};
use if_addrs::IfAddr;
use tracing::warn;

use crate::host::lan::firewall::{Network, Policy, Profile, Rules, subnet};

const NAME: &str = "Airhand - LAN (managed)";
const DESCRIPTION: &str = "Airhand LAN sharing (app.airhand.lan.v1)";

pub(crate) struct Subscription(i64);

impl Drop for Subscription {
    fn drop(&mut self) {
        let _ = NetworkInformation::RemoveNetworkStatusChanged(self.0);
    }
}

pub(crate) fn subscribe(changed: std::sync::Arc<tokio::sync::Notify>) -> Option<Subscription> {
    let handler = NetworkStatusChangedEventHandler::new(move |_| {
        changed.notify_one();
        Ok(())
    });
    NetworkInformation::NetworkStatusChanged(&handler)
        .ok()
        .map(Subscription)
}

struct Com(bool);

impl Com {
    fn enter() -> Result<Self> {
        let hr = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
        if hr != RPC_E_CHANGED_MODE {
            hr.ok()?;
        }
        Ok(Self(hr.is_ok()))
    }
}

impl Drop for Com {
    fn drop(&mut self) {
        if self.0 {
            unsafe { CoUninitialize() };
        }
    }
}

fn policy() -> Result<INetFwPolicy2> {
    Ok(unsafe { CoCreateInstance(&NetFwPolicy2, None, CLSCTX_INPROC_SERVER) }?)
}

fn mask(profile: Profile) -> NET_FW_PROFILE_TYPE2 {
    match profile {
        Profile::Public => NET_FW_PROFILE2_PUBLIC,
        Profile::Private => NET_FW_PROFILE2_PRIVATE,
        Profile::Domain => NET_FW_PROFILE2_DOMAIN,
    }
}

fn networks() -> Result<Vec<Network>> {
    let _com = Com::enter()?;
    let fw = policy()?;
    let adapters = if_addrs::get_if_addrs()?;
    let mut networks = Vec::new();
    // COM 对象都不离开这个线程。同时可能有几种网络类型：每个连接对应它自己的网卡
    unsafe {
        let nlm: INetworkListManager = CoCreateInstance(&NetworkListManager, None, CLSCTX_ALL)?;
        let connections = nlm.GetNetworkConnections()?;
        loop {
            let mut item = [None];
            connections.Next(&mut item, None)?;
            let [Some(connection)] = item else { break };
            if !connection.IsConnected()?.as_bool() {
                continue;
            }
            let adapter = format!("{{{:?}}}", connection.GetAdapterId()?);
            let network = connection.GetNetwork()?;
            let profile = match network.GetCategory()? {
                NLM_NETWORK_CATEGORY_PUBLIC => Profile::Public,
                NLM_NETWORK_CATEGORY_PRIVATE => Profile::Private,
                NLM_NETWORK_CATEGORY_DOMAIN_AUTHENTICATED => Profile::Domain,
                _ => continue,
            };
            let mask = mask(profile);
            let policy = if !fw.get_FirewallEnabled(mask)?.as_bool() {
                Policy::Disabled
            } else if fw.get_BlockAllInboundTraffic(mask)?.as_bool()
                || fw.LocalPolicyModifyState()? != NET_FW_MODIFY_STATE_OK
            {
                Policy::Restricted
            } else {
                Policy::Enabled
            };
            let identity = format!(
                "{adapter}/{:?}/{:?}",
                network.GetNetworkId()?,
                connection.GetConnectionId()?
            );
            for iface in &adapters {
                if !iface.is_oper_up()
                    || iface.is_p2p()
                    || iface.name.is_empty()
                    || !iface.adapter_name.eq_ignore_ascii_case(&adapter)
                {
                    continue;
                }
                let prefix = match &iface.addr {
                    IfAddr::V4(v) => v.prefixlen,
                    IfAddr::V6(v) => v.prefixlen,
                };
                let Some(subnet) = subnet(iface.ip(), prefix) else {
                    continue;
                };
                networks.push(Network {
                    identity: identity.clone(),
                    name: network.GetName()?.to_string(),
                    interface: iface.name.clone(),
                    ip: iface.ip(),
                    subnet,
                    profile,
                    policy,
                });
            }
        }
    }
    // 两块网卡地址相同时分不清是哪一块，都不要
    networks.sort_by_key(|n| n.ip);
    let mut unique = Vec::new();
    for group in networks.chunk_by(|a, b| a.ip == b.ip) {
        if let [network] = group {
            unique.push(network.clone());
        }
    }
    Ok(unique)
}

fn executable() -> Result<String> {
    let exe = std::env::current_exe()?;
    Ok(exe
        .to_str()
        .context("invalid host executable path")?
        .to_owned())
}

/// INetFwRule::Interfaces 要 SAFEARRAY(VARIANT)，不是 SAFEARRAY(BSTR)
fn interfaces(alias: &str) -> Result<VARIANT> {
    let name = VARIANT::from(alias);
    // SAFETY: 数组一建好就归 VARIANT 所有，出错时也会释放。SafeArrayPutElement 复制那一个 BSTR
    unsafe {
        let array = SafeArrayCreateVector(VT_VARIANT, 0, 1);
        ensure!(!array.is_null(), "cannot allocate firewall interface array");
        let value = VARIANT {
            Anonymous: VARIANT_0 {
                Anonymous: ManuallyDrop::new(VARIANT_0_0 {
                    vt: VT_ARRAY | VT_VARIANT,
                    Anonymous: VARIANT_0_0_0 { parray: array },
                    ..Default::default()
                }),
            },
        };
        SafeArrayPutElement(array, &0, std::ptr::from_ref(&name).cast())?;
        Ok(value)
    }
}

fn single_interface(value: &VARIANT, expected: &str) -> Result<bool> {
    if value.vt() != VT_ARRAY | VT_VARIANT {
        return Ok(false);
    }
    // SAFETY: 上面确认了是数组。SafeArrayGetElement 复制到一个空的 VARIANT，数组仍归原来的
    unsafe {
        let array = value.Anonymous.Anonymous.Anonymous.parray;
        if array.is_null() || SafeArrayGetDim(array) != 1 {
            return Ok(false);
        }
        let index = SafeArrayGetLBound(array, 1)?;
        if SafeArrayGetUBound(array, 1)? != index {
            return Ok(false);
        }
        let mut item = VARIANT::default();
        SafeArrayGetElement(array, &index, std::ptr::from_mut(&mut item).cast())?;
        Ok(BSTR::try_from(&item)? == expected)
    }
}

/// 所有限制都设好了才交给系统，哪一项设不上就不加
fn rule(network: &Network, port: u16) -> Result<INetFwRule> {
    ensure!(
        port != 0 && network.policy == Policy::Enabled,
        "invalid LAN rule"
    );
    unsafe {
        let rule: INetFwRule = CoCreateInstance(&NetFwRule, None, CLSCTX_INPROC_SERVER)?;
        rule.SetName(&NAME.into())?;
        rule.SetDescription(&DESCRIPTION.into())?;
        rule.SetApplicationName(&executable()?.into())?;
        rule.SetDirection(NET_FW_RULE_DIR_IN)?;
        rule.SetProtocol(NET_FW_IP_PROTOCOL_UDP.0)?;
        rule.SetLocalPorts(&port.to_string().into())?;
        rule.SetLocalAddresses(&network.ip.to_string().into())?;
        rule.SetRemoteAddresses(&network.subnet.as_str().into())?;
        rule.SetProfiles(mask(network.profile).0)?;
        rule.SetInterfaces(&interfaces(&network.interface)?)?;
        rule.SetEdgeTraversal(VARIANT_FALSE)?;
        rule.SetAction(NET_FW_ACTION_ALLOW)?;
        rule.SetEnabled(VARIANT_TRUE)?;
        Ok(rule)
    }
}

fn owned(rules: &INetFwRules) -> Result<Option<INetFwRule>> {
    unsafe {
        let existing = match rules.Item(&NAME.into()) {
            Ok(rule) => rule,
            Err(e) if e.code() == ERROR_FILE_NOT_FOUND.to_hresult() => return Ok(None),
            Err(e) => return Err(e.into()),
        };
        ensure!(
            existing.Description()? == DESCRIPTION
                && existing
                    .ApplicationName()?
                    .to_string()
                    .eq_ignore_ascii_case(&executable()?)
                && existing.Direction()? == NET_FW_RULE_DIR_IN
                && existing.Action()? == NET_FW_ACTION_ALLOW
                && existing.Protocol()? == NET_FW_IP_PROTOCOL_UDP.0,
            "firewall rule name belongs to another application or installation"
        );
        Ok(Some(existing))
    }
}

fn matches_rule(actual: &INetFwRule, expected: &INetFwRule, alias: &str) -> Result<bool> {
    unsafe {
        Ok(actual.Enabled()?.as_bool()
            && !actual.EdgeTraversal()?.as_bool()
            && actual.Profiles()? == expected.Profiles()?
            && actual.LocalPorts()? == expected.LocalPorts()?
            && actual.LocalAddresses()? == expected.LocalAddresses()?
            && actual.RemoteAddresses()? == expected.RemoteAddresses()?
            && single_interface(&actual.Interfaces()?, alias)?)
    }
}

pub(crate) struct Firewall;

/// 撤掉可能留着的规则：被控端启动前、停下后，服务停止、卸载时
pub(super) fn cleanup() {
    if let Err(e) = Firewall.remove() {
        warn!("can't remove the LAN firewall rule: {e:#}");
    }
}

impl Rules for Firewall {
    fn networks(&self) -> Result<Vec<Network>> {
        networks()
    }

    fn install(&mut self, network: &Network, port: u16) -> Result<()> {
        // 手动运行的 --agent 不是服务里的
        ensure!(
            super::installed_here(),
            "not the registered host service"
        );
        let _com = Com::enter()?;
        let rules = unsafe { policy()?.Rules()? };
        ensure!(owned(&rules)?.is_none(), "LAN rule already exists");
        let new = rule(network, port)?;
        unsafe { rules.Add(&new)? };
        let actual = owned(&rules)?.context("Windows did not save the LAN rule")?;
        ensure!(
            matches_rule(&actual, &new, &network.interface)? && networks()?.contains(network),
            "Windows network or LAN rule scope changed"
        );
        Ok(())
    }

    fn present(&self, network: &Network, port: u16) -> Result<bool> {
        let _com = Com::enter()?;
        let rules = unsafe { policy()?.Rules()? };
        let Some(actual) = owned(&rules)? else {
            return Ok(false);
        };
        matches_rule(&actual, &rule(network, port)?, &network.interface)
    }

    fn remove(&mut self) -> Result<()> {
        let _com = Com::enter()?;
        let rules = unsafe { policy()?.Rules()? };
        if owned(&rules)?.is_some() {
            unsafe { rules.Remove(&NAME.into())? };
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn public_and_private_are_distinct_single_profiles() {
        assert_eq!(mask(Profile::Public), NET_FW_PROFILE2_PUBLIC);
        assert_eq!(mask(Profile::Private), NET_FW_PROFILE2_PRIVATE);
        assert_eq!(mask(Profile::Domain), NET_FW_PROFILE2_DOMAIN);
    }

    /// 读真的网卡，建出规则对象但不加进系统：不要管理员权限，不改防火墙
    #[test]
    #[ignore = "requires a connected Windows LAN and Firewall service"]
    fn check_local_adapters_and_detached_rules() -> Result<()> {
        let connected = networks()?;
        ensure!(!connected.is_empty(), "no LAN profiles");
        assert_eq!(connected, networks()?);
        let _com = Com::enter()?;
        let rules = unsafe { policy()?.Rules()? };
        let _ = owned(&rules)?;
        for mut network in connected {
            println!(
                "{}: {} {:?} {:?}",
                network.interface, network.ip, network.profile, network.policy
            );
            network.policy = Policy::Enabled;
            for profile in [Profile::Public, Profile::Private] {
                network.profile = profile;
                let detached = rule(&network, 4434)?;
                assert!(matches_rule(&detached, &detached, &network.interface)?);
                assert!(!matches_rule(&detached, &detached, "another adapter")?);
                unsafe {
                    assert_eq!(detached.ApplicationName()?.to_string(), executable()?);
                    assert_eq!(detached.Protocol()?, NET_FW_IP_PROTOCOL_UDP.0);
                    assert_eq!(detached.Profiles()?, mask(profile).0);
                    assert_eq!(detached.Direction()?, NET_FW_RULE_DIR_IN);
                    assert_eq!(detached.Action()?, NET_FW_ACTION_ALLOW);
                    assert!(detached.Enabled()?.as_bool());
                    assert!(!detached.EdgeTraversal()?.as_bool());
                    assert_eq!(detached.LocalPorts()?.to_string(), "4434");
                    assert_ne!(detached.LocalAddresses()?.to_string(), "*");
                    assert_ne!(detached.RemoteAddresses()?.to_string(), "*");
                    assert_eq!(detached.Interfaces()?.vt(), VT_ARRAY | VT_VARIANT);
                }
            }
        }
        Ok(())
    }
}
