//! 控制端从哪里进来：中转服务器上的登记，或者局域网监听（见 [`airhand_link::lan`]）。两个入口各有自己的身份、
//! 配对和会话，互不相通，共用同一份采集。局域网默认不开，由 Kotlin / Swift 打开（[`super::Op::Lan`]）。
//!
//! 画面、声音的分发按本机自己编的会话号，不用线上的会话 ID：两个入口的 ID 由不同的一方决定，可能相同。

use std::collections::BTreeMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use airhand_link::host::{
    Admission, Admitted, Gate, HostCmd, HostEvents, Pairing, PairingState, PairingStore,
};
use airhand_link::secure::{Identity, PairingAttempt};
use airhand_link::{LinkConfig, ServerState};
use airhand_proto::handshake::{PublicKey, SessionMode};
use airhand_proto::signal::Reclaim;
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::sync::{mpsc, watch};
use tokio::task::JoinHandle;

use super::{Shared, session};
use crate::queue::Queue;
use crate::rt::rt;
use crate::{hex, unhex};

/// 局域网监听停下来最多等多久：通知控制端、放开端口
const STOP: Duration = Duration::from_millis(2500);

/// 局域网共享的配置
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct LanConfig {
    pub port: u16,
    /// 每次打开（或改了端口）换一个，原样放在事件的 `lan` 里：上一次留在队列里的事件据此丢掉
    pub generation: u32,
    /// 局域网入口自己的身份（64 位十六进制的私钥），不能用中转的那个。没有时生成一个，用 `identity` 事件交出来保存
    pub identity: Option<String>,
    /// 局域网入口自己的配对状态。没有时生成一个配对码，用 `pairing` 事件交出来保存
    pub pairing: Option<PairingState>,
}

impl LanConfig {
    /// 保存的身份坏了时出错，不悄悄换一个：配对过的控制端会以为换了一台设备
    pub(super) fn check(&self) -> Result<Option<Identity>> {
        ensure!(self.port != 0, "invalid LAN port");
        let Some(key) = &self.identity else {
            return Ok(None);
        };
        let key = unhex::<32>(key).context("invalid LAN identity")?;
        ensure!(key != [0; 32], "invalid LAN identity");
        Ok(Some(Identity::from_private(key)))
    }
}

/// 一个入口的事件。中转的和以前一样，局域网的多一个 `"lan": generation`
pub(super) struct Events {
    lan: Option<u32>,
    active: AtomicBool,
    queue: Arc<Queue<String>>,
}

impl Events {
    pub fn new(queue: Arc<Queue<String>>, lan: Option<u32>) -> Arc<Self> {
        Arc::new(Self {
            lan,
            active: AtomicBool::new(true),
            queue,
        })
    }

    fn push(&self, mut event: Value) {
        if self.active.load(Ordering::Acquire) {
            if let Some(generation) = self.lan {
                event["lan"] = json!(generation);
            }
            self.queue.push(event.to_string());
        }
    }
}

/// 配对状态交给 Kotlin：`{"type":"pairing","state":{code, locked, paired}}`，它保存下来、显示在"共享本机"页，
/// 下次开始共享时传回来
struct PairingEvents(Arc<Events>);

impl PairingStore for PairingEvents {
    fn changed(&self, state: &PairingState) {
        self.0.push(json!({ "type": "pairing", "state": state }));
    }
}

/// 告诉 Kotlin 的控制端列表里的一项
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct ControllerView {
    /// 本机的会话号，字符串
    id: String,
    /// 控制端的公钥（64 位十六进制）：同一台设备断线重连也是它，Kotlin 按它更新同一条提醒
    key: String,
    /// 控制端在加密握手里确认过的名称
    name: String,
    ip: String,
    /// 安全码：控制端显示的是同一个，两边的人可以对一下（见 `airhand_proto::handshake`）
    safety: String,
    /// 这次刚用配对码配对（不是之前配对过的）
    just_paired: bool,
    view_only: bool,
}

#[derive(Default)]
struct Client {
    viewer: Option<ControllerView>,
    /// 剪贴板文件（控制端也支持时才有）
    files: Option<airhand_link::files::Files>,
}

pub(super) struct Channel {
    pub shared: Arc<Shared>,
    events: Arc<Events>,
    identity: Identity,
    /// 配对码和配对过的控制端（认的是它们在端到端握手里的公钥，服务器冒充不了），由 Kotlin 保存
    pub pairing: Pairing,
    clients: Mutex<BTreeMap<u64, Client>>,
}

impl Channel {
    pub fn new(
        shared: Arc<Shared>,
        events: Arc<Events>,
        identity: Option<Identity>,
        pairing: Option<PairingState>,
    ) -> Arc<Self> {
        let identity = identity.unwrap_or_else(|| {
            let id = Identity::generate();
            events.push(json!({ "type": crate::ctl::IDENTITY_EVENT, "key": hex(id.private()) }));
            id
        });
        let pairing = Pairing::new(pairing, PairingEvents(events.clone()));
        // 现在的配对状态给"共享本机"页显示（新生成的配对码上面已经发过一次，再发一次也没关系）
        PairingEvents(events.clone()).changed(&pairing.state());
        Arc::new(Self {
            shared,
            events,
            identity,
            pairing,
            clients: Mutex::default(),
        })
    }

    /// 登记一个新会话。入口已经关了时没有
    pub fn session(self: &Arc<Self>) -> Option<Arc<Session>> {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        let mut clients = self.clients.lock().unwrap();
        if !self.events.active.load(Ordering::Acquire) {
            return None;
        }
        let id = NEXT.fetch_add(1, Ordering::Relaxed);
        clients.insert(id, Client::default());
        Some(Arc::new(Session {
            id,
            channel: self.clone(),
        }))
    }

    fn report(&self, clients: &BTreeMap<u64, Client>) {
        let list: Vec<_> = clients.values().filter_map(|c| c.viewer.as_ref()).collect();
        self.events
            .push(json!({ "type": "controllers", "list": list }));
    }

    fn remove_media(&self, id: u64) {
        self.shared.video.remove(id);
        self.shared.audio.unsubscribe(id);
    }

    /// 关掉这个入口：之后没有事件、没有新会话，现有的会话立刻收不到画面和声音
    fn close(&self) {
        let mut clients = self.clients.lock().unwrap();
        self.events.active.store(false, Ordering::Release);
        for id in std::mem::take(&mut *clients).into_keys() {
            self.remove_media(id);
        }
    }

    pub fn offer(&self, provider: &Arc<crate::files::FdFiles>) {
        for client in self.clients.lock().unwrap().values() {
            if let Some(files) = &client.files {
                files.offer(provider.clone());
            }
        }
    }
}

/// 和桌面版一样：没配对过的控制端都要输入配对码（显示在"共享本机"页），配对过的直接连上。
/// 只凭控制码（或地址）进不来：服务器知道所有控制码
impl Gate for Channel {
    fn view_only(&self) -> watch::Receiver<bool> {
        self.shared.view_only.subscribe()
    }

    fn identity(&self) -> Identity {
        self.identity.clone()
    }

    fn begin_pairing(&self) -> Option<Box<dyn PairingAttempt + '_>> {
        if !self.events.active.load(Ordering::Acquire) {
            return None;
        }
        self.pairing.begin()
    }

    fn is_known(&self, key: &PublicKey) -> bool {
        self.events.active.load(Ordering::Acquire) && self.pairing.is_known(key)
    }
}

/// 被控端服务发生的事变成给 Kotlin 的事件（控制码由 Kotlin 保存）
impl HostEvents for Channel {
    fn lan_addresses(&self, addresses: Vec<std::net::SocketAddr>) {
        self.events
            .push(json!({ "type": "lanAddresses", "addresses": addresses }));
    }

    fn server(&self, state: ServerState) {
        self.events
            .push(json!({ "type": "server", "state": state }));
    }

    async fn registered(&self, code: Reclaim, _changed: bool) {
        self.events
            .push(json!({ "type": "registered", "code": code.code, "secret": hex(&code.secret) }));
    }

    async fn released(&self) {
        self.events.push(json!({ "type": "released" }));
    }

    fn ended(&self, _wire_id: u64) {
        // 会话自己注销（Session 的 Drop），取消时也一样
    }

    fn offline(&self) {
        let mut clients = self.clients.lock().unwrap();
        for client in clients.values_mut() {
            client.viewer = None;
        }
        self.report(&clients);
    }

    fn kicked(&self, cmd: HostCmd) {
        // 更换控制码：配对码也换一个、配对过的全部忘掉（和桌面版一样）；只是断开所有控制端的话，配对过的还能连回来
        if cmd == HostCmd::NewCode {
            self.pairing.reset();
        }
    }
}

/// 一个会话在它的入口上的登记，丢掉时注销
pub(super) struct Session {
    pub id: u64,
    pub channel: Arc<Channel>,
}

impl Session {
    /// 和 [`Channel::close`] 用同一把锁：入口关了之后，晚到的请求不能再把采集打开
    pub fn while_active(&self, run: impl FnOnce(&Shared)) {
        let clients = self.channel.clients.lock().unwrap();
        if clients.contains_key(&self.id) {
            run(&self.channel.shared);
        }
    }

    /// 控制端确认了握手：在列表里显示它（Kotlin 随之提醒本机用户有人连上来了）
    pub fn admitted(&self, ip: std::net::IpAddr, a: &Admitted) {
        self.update(|c| {
            c.viewer = Some(ControllerView {
                id: self.id.to_string(),
                key: hex(&a.key),
                name: a.name.clone(),
                ip: ip.to_string(),
                safety: a.safety.clone(),
                just_paired: a.admission == Admission::Paired,
                view_only: a.mode == SessionMode::ViewOnly,
            });
        });
    }

    pub fn set_view_only(&self, on: bool) {
        self.update(|c| {
            if let Some(v) = &mut c.viewer {
                v.view_only = on;
            }
        });
    }

    pub fn set_files(&self, files: airhand_link::files::Files) {
        if let Some(c) = self.channel.clients.lock().unwrap().get_mut(&self.id) {
            c.files = Some(files);
        }
    }

    fn update(&self, change: impl FnOnce(&mut Client)) {
        let mut clients = self.channel.clients.lock().unwrap();
        if let Some(client) = clients.get_mut(&self.id) {
            change(client);
            self.channel.report(&clients);
        }
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        let mut clients = self.channel.clients.lock().unwrap();
        if let Some(client) = clients.remove(&self.id) {
            self.channel.remove_media(self.id);
            if client.viewer.is_some() {
                self.channel.report(&clients);
            }
        }
    }
}

/// 在运行的入口
pub(super) struct Registration {
    pub channel: Arc<Channel>,
    lan: bool,
    commands: mpsc::UnboundedSender<HostCmd>,
    task: Option<JoinHandle<()>>,
}

impl Registration {
    /// `after`：先等它结束（上一个局域网监听放开端口）
    pub fn start(
        channel: Arc<Channel>,
        link: LinkConfig,
        reclaim: Option<Reclaim>,
        after: Option<JoinHandle<()>>,
    ) -> Self {
        let lan = link.is_lan();
        let (commands, rx) = mpsc::unbounded_channel();
        let events = channel.clone();
        let gate = channel.clone();
        let task = rt().spawn(async move {
            if let Some(previous) = after {
                let _ = previous.await;
            }
            let run = move |inc| {
                let local = gate.session();
                async move {
                    if let Some(local) = local {
                        let _ = session::run(inc, local).await;
                    }
                }
            };
            airhand_link::host::run(Arc::new(link), true, reclaim, events, run, rx).await;
        });
        Self {
            channel,
            lan,
            commands,
            task: Some(task),
        }
    }

    pub fn send(&self, command: HostCmd) {
        let _ = self.commands.send(command);
    }

    /// 停下来，不等。返回的任务结束时端口已经放开。中转的直接中止：会话、QUIC 连接依次释放（自动发送关闭帧）
    pub fn stop(mut self) -> Option<JoinHandle<()>> {
        self.shut()
    }

    fn shut(&mut self) -> Option<JoinHandle<()>> {
        let mut task = self.task.take()?;
        self.channel.close();
        if !self.lan {
            task.abort();
            return None;
        }
        self.send(HostCmd::Stop);
        Some(rt().spawn(async move {
            if tokio::time::timeout(STOP, &mut task).await.is_err() {
                task.abort();
                let _ = task.await;
            }
        }))
    }
}

impl Drop for Registration {
    fn drop(&mut self) {
        self.shut();
    }
}
