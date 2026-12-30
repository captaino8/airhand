//! 被控端的端到端身份和授权（协议见 `airhand_proto::handshake`）：本机的身份密钥、配对码、配对过的控制端。
//!
//! * 都保存在 config.toml 里（`[host]`、`[[paired]]`，见 [`crate::config`]），身份密钥和配对码加密保存；
//! * 配对的规则（没配对过的都要配对码、连错几次暂停、换码之后旧握手作废）和 Android 共用，在
//!   [`airhand_link::host::pairing`]；这里只管保存到哪里、托盘里显示什么；
//! * 更换控制码时配对码也换一个、配对过的控制端全部忘掉（见 [`DesktopGate::reset`]）；
//! * 局域网直连另有一份（[`Realm::Lan`]）：身份、配对码、配对过的控制端、输错的次数都和经中转的分开，
//!   **只认在局域网里配对过的**，不认同账号的公钥，也不去问账号服务器。

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock};
use tokio::sync::watch;

use airhand_link::host::{Admitted, Gate, Pairing, PairingState, PairingStore};
use airhand_link::secure::{Identity, PairingAttempt, hex};
use airhand_proto::handshake::PublicKey;
use tracing::{info, warn};

use crate::config::{self, Realm};
use crate::status::StatusHub;

static VIEW_ONLY: LazyLock<watch::Sender<bool>> =
    LazyLock::new(|| watch::Sender::new(config::settings().host_view_only));
static EXCLUSIVE_CONTROL: LazyLock<AtomicBool> =
    LazyLock::new(|| AtomicBool::new(config::settings().host_exclusive_control));

pub fn exclusive_control_enabled() -> bool {
    EXCLUSIVE_CONTROL.load(Ordering::Acquire)
}

/// 前台被控端（`airhand --serve`）在终端里显示有人请求配对。图形界面不用它
#[cfg(target_os = "linux")]
static PAIRING_WATCH: std::sync::OnceLock<tokio::sync::mpsc::UnboundedSender<()>> =
    std::sync::OnceLock::new();

/// 只能调用一次
#[cfg(target_os = "linux")]
pub(crate) fn watch_pairing() -> tokio::sync::mpsc::UnboundedReceiver<()> {
    let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
    let _ = PAIRING_WATCH.set(tx);
    rx
}

pub struct DesktopGate {
    identity: Identity,
    pairing: Pairing,
    hub: StatusHub,
    realm: Realm,
}

/// 配对状态写进 config.toml，托盘里显示配对码、暂停了没有、配对过几个
struct ConfigStore(StatusHub, Realm);

impl PairingStore for ConfigStore {
    fn changed(&self, state: &PairingState) {
        if let Err(e) = config::save_pairing_state(self.1, state) {
            warn!("can't save the pairing state: {e:#}");
        }
        publish(&self.0, self.1, state);
    }
}

fn publish(hub: &StatusHub, realm: Realm, state: &PairingState) {
    let pairing = Some(state.code.clone());
    let (locked, paired) = (state.locked, state.paired.len());
    hub.send_if_modified(|s| {
        if realm == Realm::Lan {
            let lan = s.host.lan.get_or_insert_default();
            let changed =
                lan.pairing != pairing || lan.pairing_locked != locked || lan.paired != paired;
            lan.pairing = pairing;
            lan.pairing_locked = locked;
            lan.paired = paired;
            return changed;
        }
        let changed =
            s.host.pairing != pairing || s.host.pairing_locked != locked || s.host.paired != paired;
        s.host.pairing = pairing;
        s.host.pairing_locked = locked;
        s.host.paired = paired;
        changed
    });
}

impl DesktopGate {
    /// 读出 config.toml 里的身份、配对码、配对过的控制端；没有的生成并保存（写不进去的只在这次运行里有效）
    pub fn load(hub: StatusHub, realm: Realm) -> Arc<Self> {
        hub.send_modify(|s| {
            s.host.view_only = Some(*VIEW_ONLY.borrow());
            s.host.exclusive_control = Some(exclusive_control_enabled());
        });
        let saved = config::host_security(realm);
        let identity = match saved.key {
            Some(k) => Identity::from_private(k),
            None => {
                let id = Identity::generate();
                if let Err(e) = config::save_host_key(realm, id.private()) {
                    warn!(
                        "can't save this computer's identity ({e:#}); controllers will see a new one after a restart"
                    );
                }
                info!(key = %hex(id.public()), "created this computer's end-to-end identity");
                id
            }
        };
        let pairing = Pairing::new(Some(saved.pairing), ConfigStore(hub.clone(), realm));
        let state = pairing.state();
        info!(?realm, key = %hex(identity.public()), paired = state.paired.len(), "host identity loaded");
        publish(&hub, realm, &state);
        Arc::new(Self {
            identity,
            pairing,
            hub,
            realm,
        })
    }

    #[cfg(target_os = "linux")]
    pub(super) fn status(&self) -> StatusHub {
        self.hub.clone()
    }

    /// 本机用户换一个配对码（托盘菜单）：暂停的配对也随之恢复。配对过的控制端不受影响
    pub fn new_pairing_code(&self) {
        self.pairing.new_code();
    }

    /// 忘掉所有配对过的控制端（托盘菜单）：它们下次要重新输入配对码
    pub fn forget_paired(&self) {
        self.pairing.forget();
    }

    /// 更换控制码：配对码也换一个，配对过的控制端全部忘掉
    pub fn reset(&self) {
        self.pairing.reset();
    }

    pub fn set_view_only(&self, on: bool) {
        match config::save_host_view_only(on) {
            Ok(()) => {
                VIEW_ONLY.send_replace(on);
                if on {
                    // 也结束断线后保留、没有活动会话的终端。
                    super::terminal::kill_all();
                }
            }
            Err(e) => warn!("can't change view-only access: {e:#}"),
        }
        self.hub
            .send_modify(|s| s.host.view_only = Some(*VIEW_ONLY.borrow()));
    }

    pub fn set_exclusive_control(&self, on: bool) {
        match config::save_host_exclusive_control(on) {
            Ok(()) => {
                EXCLUSIVE_CONTROL.store(on, Ordering::Release);
            }
            Err(e) => warn!("can't change exclusive control setting: {e:#}"),
        }
        self.hub
            .send_modify(|s| s.host.exclusive_control = Some(exclusive_control_enabled()));
    }

    pub fn mode_changed(&self, session_id: u64, view_only: bool) {
        self.hub.send_modify(|s| {
            if let Some(c) = s
                .host
                .controllers
                .iter_mut()
                .find(|c| c.session_id == session_id)
            {
                c.view_only = view_only;
            }
        });
    }

    pub fn ended(&self, session_id: u64) {
        self.hub.send_if_modified(|s| {
            let before = s.host.controllers.len();
            s.host.controllers.retain(|c| c.session_id != session_id);
            s.host.controllers.len() != before
        });
    }

    /// 会话已经通过认证并开始：只显示加密握手中确认过的名称。服务器的 Incoming 不发布到列表。
    pub fn admitted(&self, session_id: u64, ip: std::net::IpAddr, a: &Admitted) {
        self.hub.send_modify(|s| {
            s.host.controllers.push(crate::status::Controller {
                session_id,
                peer: airhand_proto::signal::Peer {
                    name: a.name.clone(),
                    ip,
                },
                safety: Some(a.safety.clone()),
                terminal: a.mode == airhand_proto::handshake::SessionMode::Terminal,
                application: a.mode == airhand_proto::handshake::SessionMode::Application,
                extension: matches!(a.mode, airhand_proto::handshake::SessionMode::Extension(_)),
                view_only: a.mode == airhand_proto::handshake::SessionMode::ViewOnly,
                lan: self.realm == Realm::Lan,
            });
        });
    }
}

impl Gate for DesktopGate {
    fn view_only(&self) -> watch::Receiver<bool> {
        VIEW_ONLY.subscribe()
    }

    fn identity(&self) -> Identity {
        self.identity.clone()
    }

    fn begin_pairing(&self) -> Option<Box<dyn PairingAttempt + '_>> {
        let attempt = self.pairing.begin()?;
        #[cfg(target_os = "linux")]
        if let Some(watch) = PAIRING_WATCH.get() {
            let _ = watch.send(());
        }
        Some(attempt)
    }

    fn is_known(&self, key: &PublicKey) -> bool {
        // 同账号的信任由账号服务器给出。局域网直连不依赖任何服务器，第一次必须输入配对码
        if self.realm == Realm::Lan {
            return self.pairing.is_known(key);
        }
        if self.pairing.is_known(key) || crate::custom::account::is_trusted_controller_key(key) {
            return true;
        }
        let refreshed = match tokio::runtime::Handle::try_current() {
            Ok(h) if h.runtime_flavor() == tokio::runtime::RuntimeFlavor::MultiThread => {
                tokio::task::block_in_place(crate::custom::account::refresh_trusted_keys_on_demand)
            }
            _ => crate::custom::account::refresh_trusted_keys_on_demand(),
        };
        if refreshed {
            return crate::custom::account::is_trusted_controller_key(key);
        }
        false
    }

    /// 远程终端：本机用户没关掉就提供（见 `host::terminal`）
    fn terminal(&self) -> bool {
        super::terminal::allowed()
    }

    fn extension(&self) -> bool {
        super::virtual_display::available()
    }

    #[cfg(windows)]
    fn application(&self) -> bool {
        super::capture::window::supported()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use airhand_link::host::pairing::MAX_FAILURES;

    /// 同账号的公钥是整个进程一份：用到它的测试排队
    static TRUSTED: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

    /// 名额被占满时，真的握手也被拒绝，控制端不会出现在托盘的列表里；名额放掉之后暂停配对，托盘里看得到
    #[tokio::test]
    async fn reserved_pairing_budget_rejects_a_real_handshake_without_publishing_a_controller() {
        use airhand_link::secure::{
            InitiatorParams, ResponderParams, controller_intro, initiate, respond,
        };
        let hub = crate::status::new_hub();
        let gate = DesktopGate::load(hub.clone(), Realm::Relay);
        let reserved: Vec<_> = (0..MAX_FAILURES)
            .map(|_| gate.begin_pairing().unwrap())
            .collect();
        let code = reserved[0].code().to_string();
        assert_eq!(hub.borrow().host.pairing.as_deref(), Some(code.as_str()));
        let me = Identity::generate();
        let intro = controller_intro(
            "unverified",
            "test",
            Default::default(),
            false,
            Vec::new(),
            false,
        );
        let (a, b) = tokio::io::duplex(65536);
        let (mut ar, mut aw) = tokio::io::split(a);
        let (br, mut bw) = tokio::io::split(b);
        let (initiator, init) = initiate(InitiatorParams {
            code: 123456,
            me: &me,
            host_key: None,
            pairing: Some(&code),
            intro: &intro,
        })
        .unwrap();
        let (controller, host) = tokio::join!(
            initiator.finish(&mut ar, &mut aw),
            respond(
                &init,
                &mut bw,
                async { Ok(br) },
                ResponderParams {
                    code: 123456,
                    gate: &*gate
                }
            ),
        );
        let error = controller
            .err()
            .expect("a sixth concurrent attempt must be refused");
        assert_eq!(
            error.downcast_ref::<airhand_link::Problem>(),
            Some(&airhand_link::Problem::PairingUnavailable)
        );
        assert!(host.is_err());
        assert!(hub.borrow().host.controllers.is_empty());
        drop(reserved);
        assert!(hub.borrow().host.pairing_locked);
        gate.new_pairing_code();
        assert!(!hub.borrow().host.pairing_locked);
        assert_ne!(hub.borrow().host.pairing.as_deref(), Some(code.as_str()));
    }

    /// 托盘里的配对过几个跟着变；更换控制码时全部忘掉
    #[test]
    fn the_tray_follows_the_pairing_state() {
        let hub = crate::status::new_hub();
        let gate = DesktopGate::load(hub.clone(), Realm::Relay);
        let key = *Identity::generate().public();
        assert!(gate.begin_pairing().unwrap().complete(key, "PC"));
        assert!(gate.is_known(&key));
        assert_eq!(hub.borrow().host.paired, 1);
        gate.reset();
        assert!(!gate.is_known(&key));
        assert_eq!(hub.borrow().host.paired, 0);
    }

    /// 同账号控制端公钥通过 Noise_IK 无需配对码直接放行；退出账号清空后立即拒绝
    #[tokio::test]
    async fn same_account_trusted_controller_admits_noise_ik_without_pairing_code() {
        use airhand_link::secure::{
            InitiatorParams, ResponderParams, controller_intro, initiate, respond,
        };
        let hub = crate::status::new_hub();
        let gate = DesktopGate::load(hub.clone(), Realm::Relay);
        let _keys = TRUSTED.lock().await;
        let controller_id = Identity::generate();
        let controller_hex = hex(controller_id.public());

        crate::custom::account::replace_trusted_keys(&[controller_hex]);
        assert!(gate.is_known(controller_id.public()));

        let intro = controller_intro(
            "MacBook",
            "macOS",
            Default::default(),
            false,
            Vec::new(),
            false,
        );
        let (a, b) = tokio::io::duplex(65536);
        let (mut ar, mut aw) = tokio::io::split(a);
        let (br, mut bw) = tokio::io::split(b);
        let (initiator, init) = initiate(InitiatorParams {
            code: 654321,
            me: &controller_id,
            host_key: Some(*gate.identity().public()),
            pairing: None,
            intro: &intro,
        })
        .unwrap();
        let (ctrl_res, host_res) = tokio::join!(
            initiator.finish(&mut ar, &mut aw),
            respond(
                &init,
                &mut bw,
                async { Ok(br) },
                ResponderParams {
                    code: 654321,
                    gate: &*gate,
                }
            ),
        );
        assert!(ctrl_res.is_ok(), "same-account Noise_IK should succeed: {:?}", ctrl_res.err());
        assert!(host_res.is_ok(), "host should admit same-account controller: {:?}", host_res.err());

        // Simulate logout: trusted keys cleared -> no longer known without pairing code
        crate::custom::account::replace_trusted_keys(&[]);
        assert!(!gate.is_known(controller_id.public()));
    }

    /// 同账号的、经中转配对过的控制端都不能跳过局域网的第一次配对；局域网的配对也不能用来经中转连接
    #[test]
    fn lan_pairing_is_separate_from_account_and_relay_trust() {
        let hub = crate::status::new_hub();
        let relay = DesktopGate::load(hub.clone(), Realm::Relay);
        let lan = DesktopGate::load(hub.clone(), Realm::Lan);
        assert_ne!(relay.identity().public(), lan.identity().public());
        let key = || *Identity::generate().public();

        let account = key();
        {
            let _keys = TRUSTED.blocking_lock();
            crate::custom::account::replace_trusted_keys(&[hex(&account)]);
            assert!(relay.is_known(&account));
            assert!(!lan.is_known(&account));
            crate::custom::account::replace_trusted_keys(&[]);
        }

        let paired = key();
        assert!(relay.begin_pairing().unwrap().complete(paired, "PC"));
        assert!(!lan.is_known(&paired));
        let local = key();
        assert!(lan.begin_pairing().unwrap().complete(local, "PC"));
        assert!(lan.is_known(&local) && !relay.is_known(&local));

        // 换控制码只作废经中转的；局域网输错太多次也只暂停局域网的
        relay.reset();
        assert!(lan.is_known(&local));
        for _ in 0..MAX_FAILURES {
            drop(lan.begin_pairing().unwrap());
        }
        assert!(lan.begin_pairing().is_none());
        assert!(relay.begin_pairing().is_some());
        let st = hub.borrow();
        let shown = st.host.lan.as_ref().unwrap();
        assert!(shown.pairing_locked && !st.host.pairing_locked);
        assert_eq!((shown.paired, st.host.paired), (1, 0));
    }
}
