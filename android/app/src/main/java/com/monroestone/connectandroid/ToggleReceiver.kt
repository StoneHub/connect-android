package com.monroestone.connectandroid

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** Not exported: only this app's widget can control wireless debugging. */
class ToggleReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val pending = goAsync()
        when (intent.action) {
            ACTION_TURN_OFF -> Surfaces.turnOff(context) { pending.finish() }
            else -> Reconnect.start(context) { pending.finish() }
        }
    }

    companion object {
        const val ACTION_RECONNECT = "com.monroestone.connectandroid.RECONNECT"
        const val ACTION_TURN_OFF = "com.monroestone.connectandroid.TURN_OFF"
    }
}
