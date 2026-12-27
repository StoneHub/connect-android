package com.monroestone.connectandroid

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Handler
import android.os.Looper
import androidx.core.content.edit
import androidx.core.net.toUri
import java.util.UUID

/** Wakes the widget once Wi-Fi returns, even if the app process has exited. */
class WidgetWifiRefresh : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        val app = context.applicationContext
        val id = intent.dataString ?: return
        if (id != callbackId(app)) return
        cancel(app)
        if (Surfaces.widgetIds(app).isEmpty()) return

        val main = Handler(Looper.getMainLooper())
        var pending: PendingResult? = goAsync()
        // Port discovery can queue behind a reconnect. Don't keep the broadcast open for it.
        val finish = Runnable {
            pending?.finish()
            pending = null
        }
        main.postDelayed(finish, 8_000L)
        // Give adbd time to listen on the returned network before checking the port.
        main.postDelayed({
            DebugWidgetProvider.updateAll(app, verifyPort = true) {
                main.removeCallbacks(finish)
                finish.run()
            }
        }, SETTLE_MS)
    }

    companion object {
        private const val SETTLE_MS = 3_000L
        private const val CALLBACK_ID = "callback_id"

        fun arm(context: Context) {
            if (Surfaces.widgetIds(context).isEmpty()) return
            val manager = context.getSystemService(ConnectivityManager::class.java) ?: return
            if (registeredIntent(context) != null) return

            val request = NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build()
            // Android releases a delivered registration by intent identity. Use a fresh identity so
            // a callback rearmed during a brief Wi-Fi drop isn't released along with its predecessor.
            val id = "connectandroid:widget-wifi/${UUID.randomUUID()}"
            val callback = PendingIntent.getBroadcast(context, 0, intent(context, id), PendingIntent.FLAG_IMMUTABLE)
            prefs(context).edit { putString(CALLBACK_ID, id) }
            if (runCatching { manager.registerNetworkCallback(request, callback) }.isFailure) cancel(context)
        }

        fun cancel(context: Context) {
            val callback = registeredIntent(context) ?: return
            val manager = context.getSystemService(ConnectivityManager::class.java)
            runCatching { manager?.unregisterNetworkCallback(callback) }
            callback.cancel()
            prefs(context).edit { remove(CALLBACK_ID) }
        }

        private fun registeredIntent(context: Context): PendingIntent? = callbackId(context)?.let { id ->
            PendingIntent.getBroadcast(
                context,
                0,
                intent(context, id),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_NO_CREATE,
            )
        }

        private fun intent(context: Context, id: String): Intent =
            Intent(context, WidgetWifiRefresh::class.java).setData(id.toUri())

        private fun callbackId(context: Context): String? = prefs(context).getString(CALLBACK_ID, null)

        private fun prefs(context: Context) = context.getSharedPreferences("widget_wifi", Context.MODE_PRIVATE)
    }
}
