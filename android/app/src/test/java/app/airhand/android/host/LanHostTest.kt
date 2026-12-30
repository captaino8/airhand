package app.airhand.android.host

import app.airhand.android.core.ServerState
import app.airhand.android.data.PairedDevice
import app.airhand.android.data.Pairing
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LanHostTest {
    private val listener = LanStatus(generation = 7, port = 4434)
    private val pair = Pairing("001234", false, listOf(PairedDevice("ff".repeat(32), "Desk", 1)))

    private fun viewers(vararg ids: String) = JSONObject().put("type", "controllers")
        .put("list", JSONArray(ids.map { JSONObject().put("id", it).put("key", "k$it").put("name", "PC $it") }))

    @Test fun onlyEventsOfTheCurrentListenerAreAccepted() {
        val live = HostStatus(running = true, lan = listener)
        val event = viewers("1")
        // 中转的事件没有 lan
        assertNull(live.lanFor(event))
        assertEquals(listener, live.lanFor(event.put("lan", 7)))
        for (other in listOf(6, 8, "7", 7.5, 7.0, true, JSONObject.NULL, 7L + (1L shl 32))) assertNull("$other", live.lanFor(event.put("lan", other)))
        event.put("lan", 7)
        assertNull(live.copy(running = false).lanFor(event))
        assertNull(live.copy(lan = null).lanFor(event))
        assertNull(live.copy(lan = listener.copy(generation = 8)).lanFor(event))
    }

    @Test fun viewersOfBothEntriesCountAndStayApart() {
        val relay = HostStatus(running = true, relayViewers = parseViewers(viewers("1").getJSONArray("list")))
        val both = relay.copy(lan = listener.apply(viewers("2", "3")))
        assertEquals(listOf("1", "2", "3"), both.viewers.map { it.id })
        assertEquals(listOf("1"), both.relayViewers.map { it.id })
        assertEquals(listOf("2", "3"), both.copy(relayViewers = emptyList()).viewers.map { it.id })
        assertEquals(listOf("1"), both.copy(lan = null).viewers.map { it.id })
        assertTrue(parseViewers(null).isEmpty())
        // 文件只在一个入口有能操作的设备时才发
        assertTrue(relay.canOfferFiles)
        assertTrue(both.copy(relayViewers = emptyList()).canOfferFiles)
        assertFalse(both.canOfferFiles)
        assertTrue(both.copy(relayViewers = both.relayViewers.map { it.copy(viewOnly = true) }).canOfferFiles)
        assertFalse(HostStatus(running = true).canOfferFiles)
    }

    @Test fun onlyValidAddressesOfThisPortAreShown() {
        fun event(vararg a: Any) = JSONObject().put("type", "lanAddresses").put("addresses", JSONArray(a.toList()))
        val ready = listener.apply(event("10.0.1.2:4434", "10.0.1.2:4434", "8.8.8.8:4434", "10.0.1.2:12345",
            "[FD00:0::1]:4434", "bad:4434", "192.168.1.2", "airhand://lan/10.0.0.1:4434", 4434))
        assertEquals(listOf("10.0.1.2:4434", "[fd00::1]:4434"), ready.addresses)
        assertTrue(ready.apply(event()).addresses.isEmpty())
        val state = JSONObject().put("type", "server").put("state", JSONObject().put("state", "connected"))
        assertEquals(ServerState.parse(state.getJSONObject("state")), ready.apply(state).server)
        // 中转才有的事件不改局域网的状态
        for (type in listOf("registered", "released", "serverTrust", "identity")) {
            assertEquals(ready, ready.apply(JSONObject().put("type", type).put("code", 123456)))
        }
    }

    /** 忘掉配对过的设备、换配对码之后，之前排着的旧状态不能把它们带回来 */
    @Test fun staleSnapshotsCannotRestoreRevokedPairings() {
        val forgetting = listener.copy(forgetting = true)
        assertNull(forgetting.accept(pair))
        assertEquals(listener, forgetting.accept(pair.copy(paired = emptyList())))
        val replacing = listener.copy(replacing = pair.code)
        assertNull(replacing.accept(pair))
        assertEquals(listener, replacing.accept(pair.copy(code = "555555")))
        // 两个一起：都确认了才算
        val both = listener.copy(forgetting = true, replacing = pair.code)
        assertNull(both.accept(pair.copy(code = "555555")))
        assertNull(both.accept(pair.copy(paired = emptyList())))
        assertNotNull(both.accept(Pairing("555555", false, emptyList())))
        assertEquals(listener, listener.accept(pair))
    }
}
