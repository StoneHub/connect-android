package com.monroestone.connectandroid

import android.content.Context
import androidx.core.content.edit
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/**
 * Finds the port adbd is using for wireless debugging by browsing for this
 * phone's own `_adb-tls-connect._tcp` mDNS service, the same record a Mac
 * would see on the LAN. The last good port is cached so the tile and widget
 * can show it immediately.
 */
class PortFinder(context: Context) {

    private val appContext = context.applicationContext
    private val prefs = appContext.getSharedPreferences("endpoint", Context.MODE_PRIVATE)

    fun cachedEndpoint(): Endpoint? {
        val port = prefs.getInt(KEY_PORT, 0).takeIf { it > 0 }
        return EndpointChooser.choose(localAddresses(), port)
    }

    fun clearCache() {
        prefs.edit {
            remove(KEY_PORT)
            remove(KEY_MISSED)
        }
    }

    /** True once a lookup has finished without finding the service; false again when one succeeds. */
    fun lastLookupFailed(): Boolean = prefs.getBoolean(KEY_MISSED, false)

    /**
     * Whether a miss is good evidence that the service stopped. False until a
     * lookup has worked on this phone, and after a reconnect did not help, so
     * the background check never cycles debugging over and over.
     */
    fun mayReconnectUnasked(): Boolean = prefs.getBoolean(KEY_RELIABLE, false)

    /** Looks up the port off the main thread and reports on the main thread. */
    fun findAsync(onResult: (Endpoint?) -> Unit) {
        val main = Handler(Looper.getMainLooper())
        executor.execute {
            val endpoint = find()
            main.post { onResult(endpoint) }
        }
    }

    /**
     * Blocks until this phone's service answers, or [timeoutMs] passes. One
     * lookup at a time, so an older miss cannot overwrite a newer result.
     */
    fun find(timeoutMs: Long = DISCOVERY_TIMEOUT_MS): Endpoint? = synchronized(lookupLock) {
        val cached = prefs.getInt(KEY_PORT, 0).takeIf { it > 0 && answers(it) }
        val port = cached ?: runCatching { discoverPort(timeoutMs) }.getOrNull()
        prefs.edit {
            if (port != null) {
                putInt(KEY_PORT, port)
                putBoolean(KEY_RELIABLE, true)
            } else {
                remove(KEY_PORT)
            }
            putBoolean(KEY_MISSED, port == null)
        }
        EndpointChooser.choose(localAddresses(), port)
    }

    fun reconnectDidNotHelp() {
        prefs.edit { putBoolean(KEY_RELIABLE, false) }
    }

    /** An mDNS record can outlive the service, so make sure something accepts connections. */
    private fun answers(port: Int): Boolean = runCatching {
        Socket().use { it.connect(InetSocketAddress("127.0.0.1", port), CONNECT_TIMEOUT_MS) }
    }.isSuccess

    private fun discoverPort(timeoutMs: Long): Int? {
        val nsd = appContext.getSystemService(NsdManager::class.java) ?: return null
        val own = allLocalAddresses()
        val found = LinkedBlockingQueue<NsdServiceInfo>()
        val listener = object : NsdManager.DiscoveryListener {
            override fun onServiceFound(info: NsdServiceInfo) {
                found += info
            }
            override fun onServiceLost(info: NsdServiceInfo) = Unit
            override fun onDiscoveryStarted(type: String) = Unit
            override fun onDiscoveryStopped(type: String) = Unit
            override fun onStartDiscoveryFailed(type: String, code: Int) = Unit
            override fun onStopDiscoveryFailed(type: String, code: Int) = Unit
        }
        val deadline = SystemClock.elapsedRealtime() + timeoutMs
        nsd.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener)
        try {
            // Resolve one at a time: NsdManager rejects overlapping resolves on older releases.
            while (true) {
                val left = deadline - SystemClock.elapsedRealtime()
                // A stale record can be queued again below. Even a nonempty queue must time out.
                if (left <= 0) return null
                val candidate = found.poll(left, TimeUnit.MILLISECONDS) ?: return null
                val resolved = resolve(nsd, candidate)
                @Suppress("DEPRECATION")
                val host = resolved?.host?.hostAddress?.substringBefore('%')
                if (resolved != null && host in own) {
                    if (answers(resolved.port)) return resolved.port
                    // Probably the previous port, still advertised. Ask again shortly.
                    Thread.sleep(RETRY_MS)
                    found += candidate
                }
            }
        } finally {
            runCatching { nsd.stopServiceDiscovery(listener) }
        }
    }

    @Suppress("DEPRECATION")
    private fun resolve(nsd: NsdManager, info: NsdServiceInfo): NsdServiceInfo? {
        var result: NsdServiceInfo? = null
        val done = CountDownLatch(1)
        nsd.resolveService(
            info,
            object : NsdManager.ResolveListener {
                override fun onServiceResolved(resolved: NsdServiceInfo) {
                    result = resolved
                    done.countDown()
                }
                override fun onResolveFailed(info: NsdServiceInfo, code: Int) = done.countDown()
            },
        )
        done.await(RESOLVE_TIMEOUT_MS, TimeUnit.MILLISECONDS)
        return result
    }

    /** IPv4 addresses on up, non-loopback interfaces (Wi-Fi and the Tailscale tunnel). */
    fun localAddresses(): List<String> = runCatching {
        NetworkInterface.getNetworkInterfaces().toList()
            .filter { it.isUp && !it.isLoopback }
            .flatMap { it.inetAddresses.toList() }
            .filterIsInstance<Inet4Address>()
            .mapNotNull { it.hostAddress }
    }.getOrDefault(emptyList())

    private fun allLocalAddresses(): Set<String> = runCatching {
        NetworkInterface.getNetworkInterfaces().toList()
            .flatMap { it.inetAddresses.toList() }
            .mapNotNull { it.hostAddress?.substringBefore('%') }
            .toSet()
    }.getOrDefault(emptySet())

    companion object {
        private const val SERVICE_TYPE = "_adb-tls-connect._tcp"
        private const val KEY_PORT = "port"
        private const val KEY_MISSED = "missed"
        private const val KEY_RELIABLE = "reliable"
        private const val DISCOVERY_TIMEOUT_MS = 2_500L
        private const val RESOLVE_TIMEOUT_MS = 2_000L
        private const val CONNECT_TIMEOUT_MS = 500
        private const val RETRY_MS = 300L
        private val lookupLock = Any()
        private val executor = Executors.newSingleThreadExecutor()
    }
}
