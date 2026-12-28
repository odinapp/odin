package com.odin.odin

import android.app.Activity
import android.content.Intent
import android.os.Bundle

/**
 * Receives Share -> Odin and /d/ App Links and hands them to the one OdinActivity in Odin's own task.
 *
 * OdinActivity must be singleTop (RevenueCat: other launch modes can cancel a Play purchase when the
 * user leaves for a bank or UPI app). With singleTop, a share sheet starts a second OdinActivity in
 * the sharing app's task, with its own Flutter engine, and two engines fight over the same uploads
 * and TransferService. Forwarding with NEW_TASK | CLEAR_TOP | SINGLE_TOP reaches the existing
 * OdinActivity (onNewIntent) or starts the task fresh.
 */
class IntentTrampoline : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val source = intent
        if (source != null && source.action != null) {
            val forward = Intent(source).apply {
                setClass(this@IntentTrampoline, OdinActivity::class.java)
                // Strip the share sheet's NEW_DOCUMENT / MULTIPLE_TASK flags, which would make a new task.
                // CLEAR_TOP: when a picker, chooser or permission dialog sits on top of OdinActivity,
                // SINGLE_TOP alone would stack a second OdinActivity (or, for an intent that matches
                // the task's, drop it). This closes what's above and delivers to the existing one.
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_GRANT_READ_URI_PERMISSION
            }
            try {
                startActivity(forward)
            } catch (_: SecurityException) {
                // A URI we can't re-grant fails the whole launch. Open anyway; OdinActivity
                // reports the files it can't read instead of the share vanishing.
                try {
                    startActivity(forward.apply { removeFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION) })
                } catch (_: Exception) {
                }
            } catch (_: Exception) {
                // Nothing useful to show from an invisible activity; the user can share again.
            }
        }
        finish()
        @Suppress("DEPRECATION")
        overridePendingTransition(0, 0)
    }
}
