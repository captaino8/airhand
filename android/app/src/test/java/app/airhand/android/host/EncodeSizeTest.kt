package app.airhand.android.host

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class EncodeSizeTest {
    @Test fun rivStaysInsideItsCanvasInBothOrientations() {
        assertEquals(1040 to 2304, ScreenCapture.encodeSize(1440, 3200, 0, null, riv = true))
        for ((w, h) in listOf(1440 to 3200, 3200 to 1440, 2160 to 3840, 3840 to 2160, 5120 to 2880, 1080 to 2400)) {
            val (ew, eh) = ScreenCapture.encodeSize(w, h, 0, null, riv = true)
            assertTrue("$ew x $eh", ew in 16..4096 && eh in 16..2304 && ew % 16 == 0 && eh % 16 == 0)
        }
    }

    @Test fun ordinaryCodecsKeepTheirOldSizes() {
        assertEquals(1440 to 3200, ScreenCapture.encodeSize(1440, 3200, 0, null))
        assertEquals(1088 to 2400, ScreenCapture.encodeSize(1440, 3200, 1080, null))
    }
}
