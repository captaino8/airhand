//! 被控端（手机被别人控制）：保持与服务器的连接（自动重连、取回原来的控制码），为每个控制端请求启动会话。
//!
//! 和桌面版（`client/src-tauri/src/host/`）的分工不同：屏幕采集、编码、声音、注入输入都在 Kotlin 那边
//!（MediaProjection、MediaCodec、AccessibilityService），这里只管网络：
//!
//! * Kotlin → Rust：编码好的画面 / 声音（[`Host::video_hub`] / [`Host::audio_hub`]），状态变化（[`Op`]，JSON）；
//! * Rust → Kotlin：事件队列（JSON，见 [`Host::poll_event`]）：与服务器的连接状态、分配到的控制码、
//!   正在控制的设备、需不需要画面 / 声音、控制端发来的输入和剪贴板；
//! * 画面的节奏由 [`video::VideoHub`] 控制（Kotlin 的渲染线程每一轮调用 `tick` 和 `wait_window`）。
//!
//! 与服务器的连接和会话的各条通道和桌面版共用 [`airhand_link::host`]。控制码像桌面版一样固定
//!（`Register::keep`）：Kotlin 把服务器分配的控制码和密钥保存在应用自己的数据目录里，
//! 下次启动时带上（[`HostConfig::reclaim`]）取回同一个控制码。

pub mod audio;
mod channel;
mod riv;
mod session;
pub mod video;

pub use channel::LanConfig;
pub use riv::Pixels;

use std::sync::{Arc, Mutex};
use std::time::Duration;

use airhand_link::LinkConfig;
use airhand_link::host::{Encoded, HostCmd, Outbox, PairingState};
use airhand_proto::session::{
    Codec, DisplayInfo, EncoderInfo, HostMsg, Notice, Platform, SystemAction,
};
use airhand_proto::signal::Reclaim;
use anyhow::Result;
use serde::{Deserialize, Serialize};
use serde_json::json;
use tokio::sync::{broadcast, watch};

use crate::ctl::LinkSettings;
use crate::queue::Queue;
use crate::unhex;
use channel::{Channel, Events, Registration};

/// Kotlin 传来的启动配置
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostConfig {
    #[serde(flatten)]
    pub link: LinkSettings,
    /// 应用版本，告诉控制端
    pub version: String,
    /// 上次分配到的控制码和密钥（32 位十六进制），用来取回同一个控制码
    pub reclaim: Option<SavedCode>,
    pub displays: Vec<DisplayInfo>,
    /// 手机能编码的格式
    pub codecs: Vec<Codec>,
    /// 能不能操作（无障碍服务开着没有）
    pub input: bool,
    /// 与系统无障碍权限独立的本机策略。iOS 始终只能观看。
    #[serde(default)]
    pub view_only: bool,
    /// 能接收多点触摸（Android 8+ 的连续手势）
    #[serde(default)]
    pub touch: bool,
    /// 能执行的系统操作（返回、主页……，随系统版本不同）
    #[serde(default)]
    pub actions: Vec<SystemAction>,
    /// 上次保存的配对状态（配对码、暂停了没有、配对过的控制端，见 [`airhand_link::host::pairing`]）。
    /// 没有时生成一个配对码，用 `pairing` 事件交给 Kotlin 保存
    #[serde(default)]
    pub pairing: Option<PairingState>,
    /// 告诉控制端的平台（默认 Android）。iOS 只能被看：不能操作是这个平台本来就这样，不提示"缺少权限"
    #[serde(default = "default_platform")]
    pub platform: Platform,
    /// 局域网共享：没有就是没打开。打开了的话可以没有中转服务器（`server` 是空的）
    #[serde(default)]
    pub lan: Option<LanConfig>,
}

fn default_platform() -> Platform {
    Platform::Android
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct SavedCode {
    pub code: u32,
    pub secret: String,
}

/// Kotlin 发来的状态变化 / 命令
#[derive(Debug, Deserialize)]
#[serde(tag = "op", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Op {
    /// 断开所有控制端。`lan`：只断开局域网的（`true`）或经中转的（`false`），没有就是全部
    KickAll {
        #[serde(default)]
        lan: Option<bool>,
    },
    /// 断开所有控制端并更换控制码
    NewCode,
    /// 屏幕尺寸变了（旋转）
    Displays { displays: Vec<DisplayInfo> },
    /// 编码器（重新）创建了
    Encoder { info: EncoderInfo },
    /// 无障碍服务开关变了
    Permissions { input: bool },
    ViewOnly { on: bool },
    /// 屏幕采集失败（`None` 表示恢复了）
    Capture { failure: Option<String> },
    /// 声音采集失败（`None` 表示恢复了）
    Audio { failure: Option<String> },
    /// 手机的剪贴板有新文本（Android 10 起应用在后台读不到剪贴板，只有前台时才会有）
    Clipboard { text: String },
    /// 手机上分享给 Airhand 的文件（打开着的文件描述符）：公告给所有控制端，它们粘贴时才来取（见 crate::files）
    OfferFiles { files: Vec<crate::files::FdFile> },
    /// 换一个配对码（暂停了的配对随之恢复）。`lan`：局域网入口的
    NewPairingCode {
        #[serde(default)]
        lan: bool,
    },
    /// 忘掉所有配对过的控制端。`lan`：局域网入口的
    ForgetPaired {
        #[serde(default)]
        lan: bool,
    },
    /// 打开、换端口（重新开始监听）或关掉（`null`）局域网共享，不影响经中转的会话和采集
    Lan { config: Option<LanConfig> },
}

/// 会话开始时告诉控制端的信息，以及之后的变化
pub(crate) struct Info {
    pub hostname: String,
    pub os: String,
    pub version: String,
    pub displays: Vec<DisplayInfo>,
    pub codecs: Vec<Codec>,
    pub encoder: Option<EncoderInfo>,
    pub input: bool,
    pub touch: bool,
    pub actions: Vec<SystemAction>,
    pub capture_failure: Option<String>,
    pub platform: Platform,
}

/// 会话之间共享的东西
pub(crate) struct Shared {
    pub info: Mutex<Info>,
    pub events: Arc<Queue<String>>,
    pub video: video::VideoHub,
    pub audio: audio::AudioHub,
    /// 发给所有会话的消息（显示器变化、编码器信息、提示、剪贴板……），已编码（同一条消息只编码一次），
    /// 带着走哪条通道（见 `airhand_link::host::queue`）
    pub broadcast: broadcast::Sender<Encoded>,
    view_only: watch::Sender<bool>,
}

impl Shared {
    pub fn event(&self, v: serde_json::Value) {
        self.events.push(v.to_string());
    }

    fn broadcast(&self, msg: &HostMsg) {
        // 剪贴板（最多 1 MiB）走大块通道，不挡控制消息：Outbox 按消息挑通道
        let _ = self.broadcast.send(Outbox::encode(msg));
    }

    fn notice(&self, n: Notice) {
        self.broadcast(&HostMsg::Notice(Some(n)));
    }
}

pub struct Host {
    shared: Arc<Shared>,
    /// 中转服务器上的登记。只在局域网共享时没有
    relay: Option<Registration>,
    lan: Mutex<Lan>,
}

/// 局域网入口
#[derive(Default)]
struct Lan {
    active: Option<Registration>,
    /// 关掉了的监听放开端口时结束。关掉之后马上又打开时要先等它，不然同一个端口绑定不上
    closing: Option<tokio::task::JoinHandle<()>>,
}

impl Host {
    pub fn start(cfg: HostConfig) -> Result<Arc<Host>> {
        let events = Arc::new(Queue::new(1024));
        let link = if cfg.link.server.trim().is_empty() && cfg.lan.is_some() {
            None
        } else {
            let link = cfg.link.link(events.clone())?;
            anyhow::ensure!(!link.is_lan(), "LAN sharing isn't a relay server");
            Some(link)
        };
        // 局域网的配置不对时不影响中转：打不开的原因作为它的状态交出去（见 Host::set_lan）
        let (broadcast, _) = broadcast::channel(32);
        let shared = Arc::new(Shared {
            info: Mutex::new(Info {
                hostname: cfg.link.name.clone(),
                os: cfg.link.os.clone(),
                version: cfg.version,
                displays: cfg.displays,
                codecs: cfg.codecs.clone(),
                encoder: None,
                input: cfg.input,
                touch: cfg.touch,
                actions: cfg.actions,
                capture_failure: None,
                platform: cfg.platform,
            }),
            video: video::VideoHub::new(events.clone(), &cfg.codecs),
            audio: audio::AudioHub::new(events.clone()),
            events: events.clone(),
            broadcast,
            view_only: watch::Sender::new(cfg.view_only || cfg.platform == Platform::Ios),
        });
        let relay = link.map(|link| {
            let identity = cfg.link.identity(&events);
            let channel = Channel::new(
                shared.clone(),
                Events::new(events.clone(), None),
                Some(identity),
                cfg.pairing,
            );
            let reclaim = cfg.reclaim.and_then(|s| {
                Some(Reclaim {
                    code: s.code,
                    secret: unhex::<16>(&s.secret)?,
                })
            });
            Registration::start(channel, link, reclaim, None)
        });
        let host = Arc::new(Host {
            shared,
            relay,
            lan: Mutex::default(),
        });
        host.set_lan(cfg.lan);
        Ok(host)
    }

    /// 打开、重新打开或关掉局域网监听。配置不对时不监听，原因作为局域网入口的状态交出去
    fn set_lan(&self, config: Option<LanConfig>) {
        let mut lan = self.lan.lock().unwrap();
        if let Some(previous) = lan.active.take().and_then(Registration::stop) {
            lan.closing = Some(previous);
        }
        let Some(config) = config else { return };
        let identity = match config.check() {
            Ok(identity) => identity,
            Err(e) => {
                let state = airhand_link::ServerState::Disconnected {
                    reason: airhand_link::Problem::failed(e),
                };
                self.shared.event(
                    json!({ "type": "server", "state": state, "lan": config.generation }),
                );
                return;
            }
        };
        let link = {
            let info = self.shared.info.lock().unwrap();
            LinkConfig::lan(config.port, &info.hostname, &info.os)
        };
        let events = Events::new(self.shared.events.clone(), Some(config.generation));
        let channel = Channel::new(self.shared.clone(), events, identity, config.pairing);
        let previous = lan.closing.take();
        lan.active = Some(Registration::start(channel, link, None, previous));
    }

    /// 对一个入口做一件事；它没开着就什么也不做
    fn with(&self, lan: bool, run: impl FnOnce(&Registration)) {
        if lan {
            if let Some(r) = &self.lan.lock().unwrap().active {
                run(r);
            }
        } else if let Some(r) = &self.relay {
            run(r);
        }
    }

    pub fn poll_event(&self, timeout: Duration) -> Option<String> {
        self.shared.events.pop(timeout)
    }

    pub fn video_hub(&self) -> &video::VideoHub {
        &self.shared.video
    }

    pub fn audio_hub(&self) -> &audio::AudioHub {
        &self.shared.audio
    }

    pub fn call(&self, json: &str) -> Result<()> {
        let op: Op = serde_json::from_str(json)?;
        let sh = &self.shared;
        match op {
            Op::KickAll { lan } => {
                for entry in [false, true] {
                    if lan.is_none_or(|only| only == entry) {
                        self.with(entry, |r| r.send(HostCmd::KickAll));
                    }
                }
            }
            Op::NewCode => self.with(false, |r| r.send(HostCmd::NewCode)),
            Op::Lan { config } => self.set_lan(config),
            Op::Displays { displays } => {
                let mut info = sh.info.lock().unwrap();
                if info.displays != displays {
                    info.displays = displays.clone();
                    drop(info);
                    sh.broadcast(&HostMsg::Displays {
                        displays,
                        current: 0,
                        shown: vec![0],
                    });
                }
            }
            Op::Encoder { info: e } => {
                sh.video.reset_config();
                sh.info.lock().unwrap().encoder = Some(e.clone());
                sh.broadcast(&HostMsg::Encoder(e));
            }
            Op::ViewOnly { on } => {
                if sh.info.lock().unwrap().platform != Platform::Ios {
                    sh.view_only.send_replace(on);
                }
            }
            Op::Permissions { input } => {
                let mut info = sh.info.lock().unwrap();
                if info.input != input && info.platform != Platform::Ios {
                    info.input = input;
                    drop(info);
                    sh.notice(Notice::MissingPermissions {
                        screen: false,
                        input: !input,
                    });
                }
            }
            Op::Capture { failure } => {
                let mut info = sh.info.lock().unwrap();
                if info.capture_failure != failure {
                    info.capture_failure = failure.clone();
                    drop(info);
                    sh.notice(match failure {
                        Some(detail) => Notice::CaptureFailed { detail },
                        None => Notice::CaptureRecovered,
                    });
                }
            }
            Op::Audio { failure } => sh.audio.set_failure(failure),
            Op::Clipboard { text } => {
                if !*sh.view_only.borrow()
                    && !text.is_empty()
                    && text.len() <= airhand_proto::session::MAX_CLIPBOARD_TEXT
                {
                    sh.broadcast(&HostMsg::Clipboard { text });
                }
            }
            Op::OfferFiles { files } => {
                let provider = Arc::new(crate::files::FdFiles::new(files));
                if !*sh.view_only.borrow() && !provider.is_empty() {
                    for entry in [false, true] {
                        self.with(entry, |r| r.channel.offer(&provider));
                    }
                }
            }
            Op::NewPairingCode { lan } => self.with(lan, |r| r.channel.pairing.new_code()),
            Op::ForgetPaired { lan } => self.with(lan, |r| r.channel.pairing.forget()),
        }
        Ok(())
    }
}

impl Drop for Host {
    fn drop(&mut self) {
        // 两个入口各自停下（见 Registration）。局域网的在后台通知控制端、放开端口，不挡住调用方
        self.relay = None;
        self.lan.lock().unwrap().active = None;
        self.shared.events.close();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn config_and_ops_parse() {
        let cfg: HostConfig = serde_json::from_str(
            r#"{"server":"127.0.0.1:4433","fingerprint":"","name":"Pixel 8","os":"Android 15",
                "version":"0.1.0","reclaim":{"code":123456,"secret":"00112233445566778899aabbccddeeff"},
                "displays":[{"index":0,"name":"Screen","x":0,"y":0,"width":1080,"height":2400,"primary":true}],
                "codecs":["h264","h265"],"input":false,"touch":true,"actions":["back","home","volumeUp"],
                "pairing":{"code":"482913","locked":false,"paired":[{"key":"ab","name":"PC","since":1}]}}"#,
        )
        .unwrap();
        assert_eq!(cfg.link.name, "Pixel 8");
        assert_eq!(cfg.codecs, [Codec::H264, Codec::H265]);
        assert_eq!(cfg.reclaim.unwrap().code, 123456);
        assert!(cfg.touch);
        assert_eq!(
            cfg.actions,
            [
                SystemAction::Back,
                SystemAction::Home,
                SystemAction::VolumeUp
            ]
        );
        let pairing = cfg.pairing.unwrap();
        assert_eq!((pairing.code.as_str(), pairing.paired.len()), ("482913", 1));

        for op in [
            r#"{"op":"kickAll"}"#,
            r#"{"op":"newCode"}"#,
            r#"{"op":"permissions","input":true}"#,
            r#"{"op":"capture","failure":null}"#,
            r#"{"op":"audio","failure":"no RECORD_AUDIO permission"}"#,
            r#"{"op":"clipboard","text":"hi"}"#,
            r#"{"op":"encoder","info":{"codec":"h264","name":"c2.qti.avc.encoder","hardware":true,"width":1080,"height":2400}}"#,
            r#"{"op":"displays","displays":[]}"#,
            r#"{"op":"newPairingCode"}"#,
            r#"{"op":"forgetPaired"}"#,
            r#"{"op":"kickAll","lan":true}"#,
            r#"{"op":"newPairingCode","lan":true}"#,
            r#"{"op":"lan","config":null}"#,
            r#"{"op":"lan","config":{"port":4434,"generation":2,"identity":null,"pairing":null}}"#,
        ] {
            serde_json::from_str::<Op>(op).unwrap_or_else(|e| panic!("{op}: {e}"));
        }
    }

    fn config(extra: serde_json::Value) -> HostConfig {
        let mut v = json!({
            "server": "127.0.0.1:1", "name": "Pixel", "os": "Android", "version": "test",
            "displays": [], "codecs": ["h264"], "input": false
        });
        v.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        serde_json::from_value(v).unwrap()
    }

    fn drain(host: &Host) -> Vec<serde_json::Value> {
        std::iter::from_fn(|| host.poll_event(Duration::ZERO))
            .map(|e| serde_json::from_str(&e).unwrap())
            .collect()
    }

    fn last_pairing(events: &[serde_json::Value], lan: Option<u32>) -> PairingState {
        let e = events
            .iter()
            .rfind(|e| e["type"] == "pairing" && e.get("lan") == lan.map(|g| json!(g)).as_ref())
            .expect("no pairing event");
        serde_json::from_value(e["state"].clone()).unwrap()
    }

    /// 配对状态交给 Kotlin：开始时一次（没有配对码就生成一个），之后每次变化一次。局域网的另有一份，互不影响
    #[test]
    fn each_entry_has_its_own_identity_and_pairing() {
        let host = Host::start(config(json!({}))).unwrap();
        let first = drain(&host);
        let relay = last_pairing(&first, None);
        assert_eq!(relay.code.len(), airhand_proto::PAIRING_DIGITS);
        // 没打开局域网：没有它的事件，对它的操作也什么都不做
        assert!(first.iter().all(|e| e.get("lan").is_none()));
        host.call(r#"{"op":"newPairingCode","lan":true}"#).unwrap();
        assert!(drain(&host).iter().all(|e| e["type"] != "pairing"));

        // 身份坏了、端口不对：不监听，说明原因，不生成新的
        for bad in [
            json!({"port": 4434, "generation": 1, "identity": "ab", "pairing": null}),
            json!({"port": 0, "generation": 1, "identity": null, "pairing": null}),
        ] {
            host.call(&json!({"op": "lan", "config": bad}).to_string())
                .unwrap();
            let got: Vec<_> = drain(&host)
                .into_iter()
                .filter(|e| e["lan"] == 1)
                .collect();
            assert_eq!(got.len(), 1, "{got:?}");
            assert_eq!(got[0]["state"]["state"], "disconnected");
        }

        let relay_reg = host.relay.as_ref().unwrap();
        let events = Events::new(host.shared.events.clone(), Some(7));
        let lan = Channel::new(host.shared.clone(), events, None, None);
        let got = drain(&host);
        let id = got.iter().find(|e| e["type"] == "identity").unwrap();
        assert_eq!(id["lan"], 7);
        assert_eq!(
            id["key"],
            crate::hex(airhand_link::host::Gate::identity(&*lan).private())
        );
        assert_ne!(
            airhand_link::host::Gate::identity(&*lan).public(),
            airhand_link::host::Gate::identity(&*relay_reg.channel).public()
        );
        let key = *airhand_link::secure::Identity::generate().public();
        assert!(lan.pairing.begin().unwrap().complete(key, "PC"));
        assert_eq!(last_pairing(&drain(&host), Some(7)).paired[0].name, "PC");
        assert!(!airhand_link::host::Gate::is_known(&*relay_reg.channel, &key));
        host.call(r#"{"op":"newPairingCode"}"#).unwrap();
        assert_eq!(
            last_pairing(&drain(&host), None),
            relay_reg.channel.pairing.state()
        );
    }

    #[test]
    fn a_server_is_only_optional_for_lan_sharing() {
        assert!(Host::start(config(json!({"server": "lan"}))).is_err());
        let lan = json!({"port": 0, "generation": 3, "identity": null, "pairing": null});
        let host = Host::start(config(json!({"server": "", "lan": lan}))).unwrap();
        assert!(host.relay.is_none());
        // 端口不对：没有监听，也没有碰本机的网络
        assert!(host.lan.lock().unwrap().active.is_none());
        assert_eq!(drain(&host).len(), 1);
        host.call(r#"{"op":"kickAll"}"#).unwrap();
        host.call(r#"{"op":"newCode"}"#).unwrap();
    }

    /// 关掉之后马上又打开（中间还可能有一次配置不对）：等上一个监听放开端口才开始
    #[test]
    fn turning_lan_back_on_waits_for_the_old_listener() {
        let host = Host::start(config(json!({}))).unwrap();
        // 一直不放开端口的旧监听：新的只会等着，不会真的在本机的网络上监听
        host.lan.lock().unwrap().closing = Some(crate::rt::rt().spawn(std::future::pending()));
        let set = |config: serde_json::Value| {
            host.call(&json!({"op": "lan", "config": config}).to_string())
                .unwrap()
        };
        set(json!(null));
        set(json!({"port": 0, "generation": 1, "identity": null, "pairing": null}));
        assert!(host.lan.lock().unwrap().closing.is_some());
        set(json!({"port": 4434, "generation": 2, "identity": null, "pairing": null}));
        {
            let lan = host.lan.lock().unwrap();
            assert!(lan.active.is_some() && lan.closing.is_none());
        }
        std::thread::sleep(Duration::from_millis(200));
        let events = drain(&host);
        assert!(events.iter().any(|e| e["lan"] == 2 && e["type"] == "pairing"));
        assert!(
            events
                .iter()
                .all(|e| e["lan"] != 2 || (e["type"] != "server" && e["type"] != "lanAddresses"))
        );
        // 再关掉：接着等的是刚才那个
        set(json!(null));
        assert!(host.lan.lock().unwrap().closing.is_some());
    }
}
