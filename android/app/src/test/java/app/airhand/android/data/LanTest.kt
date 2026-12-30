package app.airhand.android.data

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LanTest {
    private val key = "ab".repeat(32)
    private val token = "cd".repeat(16)

    @Test fun canonicalAddressesMatchTheNativeParser() {
        for ((input, expected) in mapOf(
            "192.168.0.14" to "192.168.0.14:4434",
            " 10.0.0.1:65535 " to "10.0.0.1:65535",
            "172.16.0.1:04434" to "172.16.0.1:4434",
            "172.31.255.254:1" to "172.31.255.254:1",
            "fdab:0::5" to "[fdab::5]:4434",
            "[fdab::5]" to "[fdab::5]:4434",
            "[FC00:0:0:0:0:0:0:9]:1234" to "[fc00::9]:1234",
            "[fdff:0:0:2:0:0:0:1]:4434" to "[fdff:0:0:2::1]:4434",
            "[fd00:0:0:1:2:0:0:3]:1" to "[fd00::1:2:0:0:3]:1",
            "[fd00:1:0:2:3:4:5:6]:1" to "[fd00:1:0:2:3:4:5:6]:1",
            "[fd00::10.0.0.1]:5" to "[fd00::a00:1]:5",
            "airhand://lan/[fd00::1]:4434" to "[fd00::1]:4434",
        )) {
            assertEquals(input, expected, Lan.input(input))
            assertEquals(expected, Lan.address(expected))
            assertTrue(input, Lan.looksLikeAddress(input))
        }
        assertFalse(Lan.looksLikeAddress("Airhand control code: 123 456\nServer: 192.168.0.1:4433"))
        assertFalse(Lan.looksLikeAddress("123-456"))
    }

    @Test fun onlyPrivateNumericAddressesAndValidPortsAreAccepted() {
        for (bad in listOf(
            "", "lan", "123456", "10.0.1", "10.0.0.01:123", "10.0.0.256:123", "10.0.0.1:0", "10.0.0.1:-1",
            "10.0.0.1:65536", "10.0.0.1:+5", "10.0.0.1:４４３４", "localhost:4434", "192.168.example.com:1",
            "10.0.0.1.evil:4434", "user@192.168.0.2:1", "https://10.0.0.1:4434", "10.0.0.1:4434?code=123456",
            "10.0.0.1:99/path", "10.0.0.1:4434\nsecret", "10.0.0.1:4434#secret", "127.0.0.1", "169.254.169.254",
            "100.64.0.1", "0.0.0.0", "8.8.8.8:123", "172.32.0.1:1", "192.169.0.1:1", "224.0.0.1",
            "[::1]:1", "ff02::1", "fe80::1", "2001:db8::1", "[fd00::1%3]:4444", "[fd00::1%0]:4444",
            "[::ffff:127.0.0.1]:4434", "[::ffff:10.0.0.1]:4434", "[fd00::1::1]:1", "[fd00::g]:1", "[fd00::1]:",
            "[fd::1]:1", "[fbff::1]:1", "[fe00::1]:1", "fc00::1%eth0", "x".repeat(1000),
        )) assertNull(bad, Lan.input(bad))
        for (bad in listOf("", "0", "00000", "65536", "99999999", "0x10", " +1", "１")) assertNull(Lan.port(bad))
    }

    @Test fun savedDevicesAreKeyedByCanonicalAddressAndNeverKeepRelayTokens() {
        var file = "[]"
        val desk = "[fd00::1]:4434"
        val other = "[fd00::1]:4435"
        val relay = "10.0.0.1:4434"
        val store = DeviceStore(relay, file) { file = it }
        store.connected(relay, "123456", "Relay", "Mac", token, "ef".repeat(32))
        store.connected("lan", "[FD00:0::1]:4434", "LAN", "Mac", token, key)
        store.rename(deviceKey("lan", desk), "Office")
        store.connected("lan", desk, "", "", null, null)
        store.connected("lan", other, "Other", "Linux", null, "11".repeat(32))
        store.connected("lan", "123456", "", "", null, key)
        val damaged = JSONArray(file)
            .put(SavedDevice("8.8.8.8:4434", server = "lan", hostKey = key).toJson())
            .put(SavedDevice("123456", server = "lan", hostKey = key).toJson())
            .put(SavedDevice("192.168.2.2:4434", server = "lan", hostKey = key, resume = token).toJson())
        val loaded = DeviceStore(relay, damaged.toString()) {}
        assertEquals(4, loaded.flow.value.size)
        val saved = loaded.get(deviceKey("lan", "[FD00::1]:04434"))!!
        assertEquals("lan/$desk", saved.id)
        assertEquals("Office", saved.title())
        assertEquals(key, saved.hostKey)
        assertTrue(loaded.flow.value.filter { it.server == "lan" }.all { it.resume == null })
        assertEquals("11".repeat(32), loaded.get(deviceKey("lan", other))?.hostKey)
        assertEquals(token, loaded.get(deviceKey(relay, "123456"))?.resume)
        assertEquals("ef".repeat(32), loaded.get(deviceKey(relay, "123456"))?.hostKey)
    }

    @Test fun lateResultsAndUndoCannotRestoreADeletedIdentity() {
        var file = "[]"
        val store = DeviceStore("home:1", file) { file = it }
        val address = "10.0.0.7:4434"
        val id = deviceKey(Lan.SERVER, address)
        fun grant(key: String, active: Boolean) =
            store.connected(Lan.SERVER, address, "Desk", "Linux", null, key) { active }
        grant(key, true)
        val old = store.get(id)!!
        store.delete(id)
        grant(key, false)
        assertNull(store.get(id))
        grant("cd".repeat(32), true)
        store.restore(old)
        assertEquals("cd".repeat(32), store.get(id)?.hostKey)
    }

    /** 选局域网直连不影响服务器的设置，也不会打开局域网共享；`lan` 不能当服务器地址 */
    @Test fun lanControlIsIndependentOfTheServers() {
        val relay = Settings(server = "home:4433", relays = listOf(Relay("work:4433")))
        assertEquals("home:4433", relay.copy(lanEnabled = true).controllerServer)
        val lan = Settings.parse(relay.copy(lanControl = true).toJson())
        assertEquals("lan", lan.controllerServer)
        assertEquals(relay.relays, lan.relays)
        assertFalse(lan.lanEnabled)
        assertEquals(relay, lan.selectRelay("home:4433"))
        assertEquals("work:4433", lan.selectRelay("work:4433").controllerServer)
        for (name in listOf("lan", "LAN", " Lan ")) {
            assertFalse(Relay.validAddress(name))
            assertEquals(relay, relay.withRelay(null, name, ""))
            assertEquals(relay, relay.withRelay("home:4433", name, ""))
            assertEquals(Settings().server, Settings.parse(relay.toJson().put("server", name)).server)
            val stored = JSONArray().put(Relay("work:4433").toJson().put("server", name))
            assertTrue(Settings.parse(relay.toJson().put("relays", stored)).relays.isEmpty())
        }
    }

    /** 身份启动 Rust 之前就保存好；忘掉配对、换配对码都不换身份 */
    @Test fun lanIdentityAndPairingAreKeptInTheirOwnFile() {
        var file: String? = null
        val store = LanStore(null as String?) { file = it }
        assertNull(file)
        val identity = store.identity()
        assertEquals(64, identity.length)
        assertEquals(identity, store.identity())
        assertNotEquals(identity, LanStore(null as String?) {}.identity())
        val pairing = Pairing("001234", true, listOf(PairedDevice("ff".repeat(32), "Desk", 1)))
        store.save(pairing)
        val reopened = LanStore(file) { file = it }
        assertEquals(identity, reopened.identity())
        assertEquals(pairing, reopened.pairing.value)
        reopened.clearCode()
        assertEquals(pairing.copy(code = "", locked = false), reopened.pairing.value)
        reopened.forget()
        assertTrue(LanStore(file) {}.pairing.value!!.paired.isEmpty())
        assertEquals(identity, LanStore(file) {}.identity())
        // 身份坏了：换一个，配对也重来
        for (bad in listOf("00".repeat(32), "zz".repeat(32), "ab")) {
            val damaged = LanStore(JSONObject(file!!).put("identity", bad).toString()) {}
            assertNull(damaged.pairing.value)
            assertNotEquals(bad, damaged.identity())
        }
    }
}
