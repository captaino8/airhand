package app.airhand.android.controller

import app.airhand.android.core.Codec
import app.airhand.android.core.Preset
import app.airhand.android.core.Problem
import app.airhand.android.data.Lan
import app.airhand.android.data.Relay
import app.airhand.android.data.SavedDevice
import app.airhand.android.data.Settings
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LanControllerTest {
    private val host = "192.168.1.2:4434"
    private val pin = "1b".repeat(32)
    private val id = "2c".repeat(32)

    @Test fun lanHasNoRelayTrustOrWatchSubscription() {
        val fp = "ab".repeat(32)
        val settings = Settings(server = "relay:1", fingerprint = "", trustedServer = "relay:1", trustedFp = fp, lanControl = true)
        val config = controllerConfig(settings, Lan.SERVER, "Phone", "Android", id)!!
        assertEquals("lan", config.getString("server"))
        assertEquals("", config.getString("fingerprint"))
        assertTrue(config.isNull("trust"))
        assertEquals(id, config.getString("identity"))
        assertFalse(config.toString().contains(fp))
        // 中转的和以前一样
        val relay = controllerConfig(settings, "relay:1", "Phone", "Android", id)!!
        assertEquals("relay:1", relay.getString("server"))
        assertEquals(fp, relay.getJSONObject("trust").getString("fp"))
        assertNull(controllerConfig(settings, "other:2", "Phone", "Android", id))

        val presence = DevicePresence(Lan.SERVER)
        val damaged = SavedDevice("123456", server = "lan", resume = "ff".repeat(16))
        assertNull(presence.replace(listOf(damaged, damaged.copy(server = Relay("relay:1").server))))
        assertTrue(presence.online.value.isEmpty())
    }

    @Test fun commandsUseTheAddressAndHostKeyWithoutARelayCredential() {
        val quality = Preset.DEFAULT.quality(Codec.H264)
        val first = Commands.connect(host, null, quality, pairing = "001234")
        assertEquals("001234", first.getString("pairing"))
        assertTrue(first.isNull("hostKey"))
        val again = Commands.connect(host, null, quality, hostKey = pin, terminal = true)
        assertTrue(again.isNull("pairing"))
        assertEquals(pin, again.getString("hostKey"))
        val action = Commands.deviceAction(SavedDevice(host, server = "lan", hostKey = pin, resume = "ff".repeat(16)), DeviceAction.LOCK_SCREEN)
        assertEquals(pin, action.getString("hostKey"))
        for (cmd in listOf(first, again, action)) {
            assertEquals(host, cmd.getString("code"))
            assertTrue(cmd.isNull("resume"))
            assertFalse(cmd.has("route"))
        }
        // 会话信息里没有凭证
        assertNull(Resume.fromJson(JSONObject().put("resume", JSONObject.NULL).optJSONArray("resume")))
    }

    /** 只重连上过、认得公钥的设备，而且只在连不上时；没有服务器可等，间隔逐渐变长 */
    @Test fun onlyVerifiedHostsAreRetried() {
        val gone = Problem("hostUnresponsive")
        assertEquals(listOf(1_000L, 2_000L, 4_000L, 8_000L, 8_000L), (1..5).map { lanRetryMs(gone, true, true, it) })
        assertNull(lanRetryMs(gone, false, true, 1))
        assertNull(lanRetryMs(gone, true, false, 1))
        for (kind in listOf("hostKeyChanged", "pairingRequired", "pairingFailed", "kicked", "failed", "peerIncompatible")) {
            assertNull(kind, lanRetryMs(Problem(kind), true, true, 1))
        }
    }
}
