package com.monroestone.connectandroid

import android.content.Context
import android.os.Handler
import android.os.Looper
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Turns wireless debugging off, waits, and turns it on again.
 *
 * Android starts its debugging service only when the switch changes from off to
 * on. If the service stops while the switch stays on (seen on Android 17), the
 * phone looks ready but refuses every computer until the switch is cycled.
 */
object Reconnect {

    private const val OFF_MS = 1_000L

    /** Long enough to answer Android's "Allow on this network?" question. */
    private const val READY_TIMEOUT_MS = 20_000L

    private val running = AtomicBoolean(false)
    private val executor = Executors.newSingleThreadExecutor()

    val inProgress: Boolean get() = running.get()

    /** Also turns debugging on when it is off. [onDone] runs on the main thread. */
    fun start(context: Context, onDone: () -> Unit = {}) {
        val app = context.applicationContext
        val main = Handler(Looper.getMainLooper())
        if (!running.compareAndSet(false, true)) {
            onDone()
            return
        }
        Surfaces.refreshAll(app)
        executor.execute {
            try {
                cycle(app)
            } finally {
                running.set(false)
                main.post {
                    Surfaces.refreshAll(app)
                    onDone()
                }
            }
        }
    }

    private fun cycle(context: Context) {
        val debugging = WirelessDebugging(context)
        val finder = PortFinder(context)
        if (debugging.isOn()) {
            if (!debugging.setOn(false)) return
            Thread.sleep(OFF_MS)
        }
        finder.clearCache()
        // Without Wi-Fi there is nothing to wait for: Android starts listening once it returns.
        if (!debugging.setOn(true) || !KeepAlive.onWifi(context)) return
        if (finder.find(READY_TIMEOUT_MS) == null) finder.reconnectDidNotHelp()
    }
}
