package app.airhand.android.data

import android.content.Context
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONObject
import java.io.File
import java.security.SecureRandom

/** `lan` 是原生接口和本机存储里保留的名字，不是中转服务器。地址的规则和 Rust 的 `airhand_link::lan::parse_address` 一样。 */
object Lan {
    const val SERVER = "lan"
    const val DEFAULT_PORT = 4434
    private const val PREFIX = "airhand://lan/"

    fun port(text: String): Int? {
        if (text.length !in 1..5 || text.any { it !in '0'..'9' }) return null
        return text.toInt().takeIf { it in 1..65535 }
    }

    /** `IP:端口` 的规范写法。只认私有 IPv4 和 IPv6 ULA 的数字地址：不查 DNS，不接受区域标识、映射地址和公网地址。 */
    fun address(input: String): String? {
        val raw = input.trim()
        if (raw.length > 64) return null
        val port = port(raw.substringAfterLast(':')) ?: return null
        val host = raw.substringBeforeLast(':', "")
        if (host.startsWith('[') && host.endsWith(']')) {
            val words = ipv6(host.substring(1, host.length - 1)) ?: return null
            return if (words[0] in 0xfc00..0xfdff) "[${compress(words)}]:$port" else null
        }
        val (a, b, c, d) = ipv4(host) ?: return null
        return "$a.$b.$c.$d:$port".takeIf { a == 10 || a == 172 && b in 16..31 || a == 192 && b == 168 }
    }

    /** 手动只输入 IP 时用默认端口；IPv6 自定义端口必须加方括号。也接受二维码里的链接。 */
    fun input(text: String): String? {
        val raw = text.trim()
        if (raw.startsWith(PREFIX)) return scan(raw)
        if (raw.length !in 1..64) return null
        return when {
            ':' !in raw || raw.endsWith(']') -> address("$raw:$DEFAULT_PORT")
            !raw.startsWith('[') && raw.count { it == ':' } > 1 -> address("[$raw]:$DEFAULT_PORT")
            else -> address(raw)
        }
    }

    /** 二维码只含规范地址，没有配对码。 */
    fun qr(target: String): String = PREFIX + requireNotNull(address(target))

    /** 扫到的二维码、打开的链接：不接受普通网址、额外路径、参数或携带配对码的内容。 */
    fun scan(payload: String): String? {
        if (!payload.startsWith(PREFIX)) return null
        val raw = payload.substring(PREFIX.length)
        return address(raw)?.takeIf { it == raw }
    }

    /** 粘贴的是不是一个地址。分享控制码的整段文字里也可能有服务器 IP，不能当成地址。 */
    fun looksLikeAddress(text: String): Boolean {
        val raw = text.trim()
        return raw.startsWith("airhand://", ignoreCase = true) || raw.startsWith('[') ||
            raw.none { it.isWhitespace() } && (raw.count { it == '.' } >= 3 || raw.count { it == ':' } >= 2)
    }

    private fun ipv4(s: String): List<Int>? = s.split('.').takeIf { it.size == 4 }?.map {
        if (it.length !in 1..3 || it.length > 1 && it.startsWith('0') || it.any { c -> c !in '0'..'9' }) return null
        it.toInt().takeIf { n -> n <= 255 } ?: return null
    }

    private fun ipv6(literal: String): List<Int>? {
        var s = literal
        // 最后 32 位可以写成 IPv4 的样子
        if ('.' in s) {
            val (a, b, c, d) = ipv4(s.substringAfterLast(':')) ?: return null
            s = "${s.substringBeforeLast(':')}:${(a * 256 + b).toString(16)}:${(c * 256 + d).toString(16)}"
        }
        fun groups(part: String): List<Int>? {
            if (part.isEmpty()) return emptyList()
            return part.split(':').map {
                if (it.length !in 1..4 || it.any { c -> c !in '0'..'9' && c !in 'a'..'f' && c !in 'A'..'F' }) return null
                it.toInt(16)
            }
        }
        val left = groups(s.substringBefore("::")) ?: return null
        val right = groups(s.substringAfter("::", "")) ?: return null
        val missing = 8 - left.size - right.size
        if (missing < 0 || ("::" in s) != (missing > 0)) return null
        return left + List(missing) { 0 } + right
    }

    /** 只压缩最长的连续零（等长时取第一段），和 Rust 的写法一样：设备按这个字符串认。 */
    private fun compress(words: List<Int>): String {
        var start = 0
        var longest = 1
        var zeros = 0
        for ((i, word) in words.withIndex()) {
            zeros = if (word == 0) zeros + 1 else 0
            if (zeros > longest) {
                start = i + 1 - zeros
                longest = zeros
            }
        }
        val parts = words.map { it.toString(16) }
        if (longest == 1) return parts.joinToString(":")
        return parts.take(start).joinToString(":") + "::" + parts.drop(start + longest).joinToString(":")
    }
}

/**
 * 局域网直连用的身份和配对（`lan.json`），和中转的（`settings.json`、`pairing.json`）分开：更换控制码、服务器不影响这里，
 * 反过来也一样。身份在启动 Rust 之前就生成并保存，刚打开就关掉也不会丢，配对过的设备下次还认得出本机。
 */
class LanStore internal constructor(text: String?, private val write: (String) -> Unit) {
    constructor(context: Context) : this(File(context.filesDir, "lan.json"))
    private constructor(file: File) : this(JsonFile.read(file), { JsonFile.write(file, it) })

    private var key: String?
    private val _pairing: MutableStateFlow<Pairing?>
    val pairing: StateFlow<Pairing?>

    init {
        val saved = text?.let { runCatching { JSONObject(it) }.getOrNull() }
        key = saved?.optString("identity")?.takeIf(::validKey)
        // 身份没了，配对过的设备也认不出本机：一起重来
        _pairing = MutableStateFlow(saved?.optJSONObject("pairing")?.takeIf { key != null }?.let { Pairing.parse(it) })
        pairing = _pairing.asStateFlow()
    }

    /** 64 位十六进制的私钥，没有就生成一个。做被控端和做控制端用同一个（和中转一样） */
    @Synchronized
    fun identity(): String = key ?: ByteArray(32).also { SecureRandom().nextBytes(it) }
        .joinToString("") { "%02x".format(it) }
        .also {
            key = it
            save()
        }

    @Synchronized
    fun save(p: Pairing) {
        if (p == _pairing.value) return
        _pairing.value = p
        save()
    }

    /** 忘掉配对过的控制端（配对码不变） */
    @Synchronized
    fun forget() {
        _pairing.value?.let { save(it.copy(paired = emptyList())) }
    }

    /** 作废现在的配对码：Rust 发来新的之前先留空，来不及收到的话下次开始时重新生成 */
    @Synchronized
    fun clearCode() {
        _pairing.value?.let { save(it.copy(code = "", locked = false)) }
    }

    private fun save() = write(
        JSONObject().put("identity", key).put("pairing", _pairing.value?.toJson() ?: JSONObject.NULL).toString(),
    )

    private companion object {
        fun validKey(key: String) = key.length == 64 && key.all { it in '0'..'9' || it in 'a'..'f' } && key.any { it != '0' }
    }
}
