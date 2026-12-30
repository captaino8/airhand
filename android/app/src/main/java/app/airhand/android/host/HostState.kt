package app.airhand.android.host

import app.airhand.android.core.ServerState
import app.airhand.android.data.Lan
import app.airhand.android.data.Pairing
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject

/**
 * 连到本机的设备：`id` 是会话 id，`key` 是它在端到端握手里的公钥（同一台设备重连也一样），
 * `safety` 是端到端加密的安全码（对方显示的是同一个），`justPaired`：这次刚用配对码配对
 */
data class Viewer(
    val id: String,
    val key: String,
    val name: String,
    val ip: String,
    val safety: String,
    val justPaired: Boolean = false,
    val viewOnly: Boolean = false,
)

internal fun parseViewers(list: JSONArray?): List<Viewer> = buildList {
    for (i in 0 until (list?.length() ?: 0)) {
        val v = list?.optJSONObject(i) ?: continue
        add(
            Viewer(
                v.optString("id"),
                v.optString("key"),
                v.optString("name"),
                v.optString("ip"),
                v.optString("safety"),
                v.optBoolean("justPaired"),
                v.optBoolean("viewOnly"),
            ),
        )
    }
}

/**
 * 局域网直连这个入口的状态，和中转的互不影响。每次打开、换端口都是新的 `generation`：Rust 把它放在事件的 `lan` 里，
 * 上一次留在队列里的事件据此丢掉
 */
data class LanStatus(
    val generation: Int,
    val port: Int,
    val server: ServerState = ServerState.Connecting,
    /** 现在能连的地址（`IP:端口`） */
    val addresses: List<String> = emptyList(),
    val viewers: List<Viewer> = emptyList(),
    /** 刚忘掉了配对过的设备 / 换了配对码（这里是旧的），Rust 还没确认：排在前面的旧事件不能把它们带回来 */
    val forgetting: Boolean = false,
    val replacing: String? = null,
) {
    /** 这个配对状态能不能保存。null：是命令之前的旧状态 */
    internal fun accept(next: Pairing): LanStatus? = when {
        forgetting && next.paired.isNotEmpty() -> null
        replacing != null && next.code == replacing -> null
        else -> copy(forgetting = false, replacing = null)
    }

    /** 除配对以外的事件改变的状态。不认识的事件不改 */
    internal fun apply(event: JSONObject): LanStatus = when (event.optString("type")) {
        "server" -> event.optJSONObject("state")?.let { copy(server = ServerState.parse(it)) } ?: this
        "lanAddresses" -> copy(addresses = parseAddresses(event.optJSONArray("addresses")))
        "controllers" -> copy(viewers = parseViewers(event.optJSONArray("list")))
        else -> this
    }

    private fun parseAddresses(list: JSONArray?): List<String> = (0 until (list?.length() ?: 0)).mapNotNull { i ->
        Lan.address(list?.opt(i) as? String ?: return@mapNotNull null)
            ?.takeIf { it.substringAfterLast(':') == port.toString() }
    }.distinct()
}

/** 本机作为被控端的状态（界面观察，[HostService] 更新）。配对码在 [app.airhand.android.data.PairingStore] 里 */
data class HostStatus(
    /** 正在共享（前台服务在运行） */
    val running: Boolean = false,
    /** 服务器分配的控制码（6 位） */
    val code: String? = null,
    val server: ServerState = ServerState.Connecting,
    /** 经中转连上来的设备 */
    val relayViewers: List<Viewer> = emptyList(),
    /** 局域网直连，没打开时为 null */
    val lan: LanStatus? = null,
    /** 有人在看画面 */
    val streaming: Boolean = false,
    /** 共享停止的原因（例如在系统里停止了录屏），显示一次 */
    val stoppedReason: String? = null,
    /** 声音共享不了的原因 */
    val audioProblem: String? = null,
) {
    /** 两个入口连上来的所有设备 */
    val viewers get() = relayViewers + lan?.viewers.orEmpty()

    /** 系统分享菜单不能选发给谁：两个入口都有能操作本机的设备时不发，免得文件到了不相干的设备上 */
    internal val canOfferFiles get() =
        relayViewers.any { !it.viewOnly } != lan?.viewers.orEmpty().any { !it.viewOnly }

    /** 事件属于正在运行的那个局域网监听时返回它的状态 */
    internal fun lanFor(event: JSONObject): LanStatus? =
        lan?.takeIf { status ->
            val generation = event.opt("lan").let { if (it is Int || it is Long) (it as Number).toLong() else null }
            running && generation == status.generation.toLong()
        }
}

object HostState {
    private val _flow = MutableStateFlow(HostStatus())
    val flow: StateFlow<HostStatus> = _flow.asStateFlow()
    val value get() = _flow.value

    @Synchronized
    fun update(f: (HostStatus) -> HostStatus) {
        _flow.value = f(_flow.value)
    }
}
