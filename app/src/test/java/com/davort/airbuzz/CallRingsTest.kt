package com.davort.airbuzz

import com.davort.airbuzz.service.CallRings
import com.davort.airbuzz.service.CallRings.Post
import com.davort.airbuzz.service.CallRings.Removal
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** When a call's ring starts, carries on and ends, against what Google's Phone app did on Davor's OPPO (26–30 Nov). */
class CallRingsTest {
    private val dialer = "com.google.android.dialer"

    @Test fun aRepostUnderTheSameKeyCarriesTheRingOn() {
        // The 0.9.15 bug: the repost was taken as a duplicate and the ring ended 0.5 s into every call.
        val r = CallRings()
        assertEquals(Post.Start("k1"), r.posted("k1", dialer, phoneRinging = true))
        assertEquals(Removal.WAIT, r.removed("k1", dialer, ringtoneMode = true))
        assertEquals(Post.Continue("k1", "k1"), r.posted("k1", dialer, phoneRinging = true))
        assertTrue(r.isRinging("k1"))
        // A later removal waits again rather than finding an old end still pending.
        assertEquals(Removal.WAIT, r.removed("k1", dialer, ringtoneMode = true))
    }

    @Test fun aRepostUnderANewKeyMovesTheRing() {
        val r = CallRings()
        r.posted("k1", dialer, phoneRinging = true)
        r.removed("k1", dialer, ringtoneMode = true)
        assertEquals(Post.Continue("k1", "k2"), r.posted("k2", dialer, phoneRinging = true))
        assertFalse(r.isRinging("k1"))
        assertEquals(listOf("k2"), r.leftRingtoneMode())
    }

    @Test fun anUpdateWithoutARemovalIsNotANewCall() {
        val r = CallRings()
        r.posted("k1", dialer, phoneRinging = true)
        assertEquals(Post.Ignore, r.posted("k1", dialer, phoneRinging = true))
    }

    @Test fun anotherAppsCallDuringTheWaitIsANewCall() {
        val r = CallRings()
        r.posted("k1", dialer, phoneRinging = true)
        r.removed("k1", dialer, ringtoneMode = true)
        assertEquals(Post.Start("w1"), r.posted("w1", "com.whatsapp", phoneRinging = false))
        assertTrue(r.isRinging("k1"))
    }

    @Test fun noRepostEndsTheRingAfterTheWait() {
        val r = CallRings()
        r.posted("k1", dialer, phoneRinging = true)
        assertEquals(Removal.WAIT, r.removed("k1", dialer, ringtoneMode = true))
        assertEquals(Removal.ALREADY_WAITING, r.removed("k1", dialer, ringtoneMode = true))
        assertTrue(r.graceOver("k1"))
        r.ended("k1")
        assertFalse(r.any)
        assertEquals(Removal.NOT_RINGING, r.removed("k1", dialer, ringtoneMode = true))
    }

    @Test fun aRemovalOnceThePhoneStoppedRingingEndsAtOnce() {
        val r = CallRings()
        r.posted("k1", dialer, phoneRinging = true)
        assertEquals(Removal.END, r.removed("k1", dialer, ringtoneMode = false))
    }

    @Test fun otherAppsRingsDontWaitOrEndWithRingtoneMode() {
        // WhatsApp's calls leave ringtone mode after about 6 s and keep ringing (26 Nov).
        val r = CallRings()
        r.posted("w1", "com.whatsapp", phoneRinging = false)
        r.posted("k1", dialer, phoneRinging = true)
        assertEquals(listOf("k1"), r.leftRingtoneMode())
        assertEquals(emptyList<String>(), r.leftRingtoneMode())
        assertEquals(Removal.END, r.removed("w1", "com.whatsapp", ringtoneMode = true))
    }

    @Test fun aRingThatAlreadyEndedIsNotEndedAgainAfterTheWait() {
        val r = CallRings()
        r.posted("k1", dialer, phoneRinging = true)
        r.removed("k1", dialer, ringtoneMode = true)
        r.leftRingtoneMode().forEach(r::ended)
        assertFalse(r.graceOver("k1"))
    }
}
