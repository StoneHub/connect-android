package com.monroestone.connectandroid

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import kotlin.concurrent.thread

/**
 * A short check while on Wi-Fi: if the switch is on but nothing is listening,
 * reconnect. Android 17 leaves the switch on when Wi-Fi drops, so
 * [AdbSettingWatcher] has no change to react to. A check that came due while
 * Wi-Fi was away runs soon after Wi-Fi returns.
 */
class StayConnectedJob : JobService() {

    override fun onStartJob(params: JobParameters): Boolean {
        val debugging = WirelessDebugging(this)
        // Off is left alone: either it was turned off by hand, or KeepAlive has a Wi-Fi callback waiting.
        if (!KeepAlive.isOn(this) || !debugging.isOn() || !KeepAlive.canEnable(this)) return false
        thread(name = "stay-connected") {
            val finder = PortFinder(this)
            // Cycling cuts live connections, so look twice, and only trust a miss if lookups work here.
            val stopped = finder.find() == null && finder.mayReconnectUnasked() && finder.find() == null
            if (stopped && debugging.isOn() && KeepAlive.onWifi(this)) {
                Reconnect.start(this) { jobFinished(params, false) }
            } else {
                Surfaces.refreshAll(this)
                jobFinished(params, false)
            }
        }
        return true
    }

    override fun onStopJob(params: JobParameters): Boolean = false

    companion object {
        private const val JOB_ID = 7_302
        private const val PERIOD_MS = 15L * 60 * 1000

        /** Keeps an already scheduled check, so opening the app does not push it back. */
        fun schedule(context: Context) {
            val scheduler = context.getSystemService(JobScheduler::class.java) ?: return
            if (scheduler.getPendingJob(JOB_ID) != null) return
            val wifi = NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .build()
            val job = JobInfo.Builder(JOB_ID, ComponentName(context, StayConnectedJob::class.java))
                .setPeriodic(PERIOD_MS)
                .setRequiredNetwork(wifi)
                .setPersisted(true)
                .build()
            runCatching { scheduler.schedule(job) }
        }

        fun cancel(context: Context) {
            context.getSystemService(JobScheduler::class.java)?.cancel(JOB_ID)
        }
    }
}
