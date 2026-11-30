package com.davort.airbuzz.service

/**
 * Which ringing-call notifications ring the Fitbit Air, and when a ring starts, carries on or ends. Kept apart from
 * Android's listener so these rules run in unit tests; [AlertListener] owns the timers and tells the engine.
 *
 * Google's Phone app removes its ringing notification 0.1–0.4 s into every call and posts it again 0.1–0.2 s later
 * (Davor's OPPO, 26–29 Nov), sometimes under the same key. A removal while the phone is in ringtone mode therefore
 * only puts the ring's end on hold ([Removal.WAIT]); a repost from the same app before [AlertListener] calls
 * [graceOver] carries the ring on ([Post.Continue]). 0.9.15 dropped a same-key repost as a duplicate, which ended
 * every call 0.5 s in.
 */
class CallRings {
    private val ringing = HashSet<String>()
    /**
     * Rings of the phone's own phone app that ran while the phone was in ringtone mode; they end when it leaves that
     * mode. Other apps' rings don't: WhatsApp's calls leave ringtone mode after about 6 s and keep ringing (26 Nov).
     */
    private val modeRinging = HashSet<String>()
    /** Rings whose notification went while the phone was still ringing, waiting for a repost: key to package. */
    private val pendingEnds = HashMap<String, String>()

    sealed interface Post {
        /** A new ring. */
        data class Start(val key: String) : Post
        /** The ring under [oldKey] carries on under [newKey] (they may be the same). */
        data class Continue(val oldKey: String, val newKey: String) : Post
        /** Already ringing: an update of the same notification. */
        data object Ignore : Post
    }

    enum class Removal {
        /** Not a ring: the notification may be a message. */
        NOT_RINGING,
        /** End the ring now. */
        END,
        /** Wait for a repost, then call [graceOver]. */
        WAIT,
        /** Its end is already waiting. */
        ALREADY_WAITING,
    }

    fun isRinging(key: String) = key in ringing

    val any: Boolean get() = ringing.isNotEmpty()

    /** A ringing-call notification was posted; [phoneRinging] says it is the phone app's, with the phone in ringtone mode. */
    fun posted(key: String, pkg: String, phoneRinging: Boolean): Post {
        if (phoneRinging) modeRinging += key
        val pending = pendingEnds.entries.firstOrNull { it.key == key || it.value == pkg }
        if (pending != null) {
            val oldKey = pending.key
            pendingEnds -= oldKey
            if (oldKey != key) { ringing -= oldKey; modeRinging -= oldKey }
            ringing += key
            return Post.Continue(oldKey, key)
        }
        return if (ringing.add(key)) Post.Start(key) else Post.Ignore
    }

    /** A notification went; [ringtoneMode] says the phone is still in ringtone mode. */
    fun removed(key: String, pkg: String, ringtoneMode: Boolean): Removal = when {
        key !in ringing -> Removal.NOT_RINGING
        key in pendingEnds -> Removal.ALREADY_WAITING
        key in modeRinging && ringtoneMode -> { pendingEnds[key] = pkg; Removal.WAIT }
        else -> Removal.END
    }

    /** The wait after [Removal.WAIT] is over with no repost: true when the ring should end now. */
    fun graceOver(key: String): Boolean {
        pendingEnds -= key
        return key in ringing
    }

    /** The ring under [key] ended. */
    fun ended(key: String) {
        pendingEnds -= key
        ringing -= key
        modeRinging -= key
    }

    /** The phone left ringtone mode: the phone app's rings that should end with it. */
    fun leftRingtoneMode(): List<String> = modeRinging.filter { it in ringing }.also { modeRinging.clear() }

    fun clearWaiting() = pendingEnds.clear()
}
