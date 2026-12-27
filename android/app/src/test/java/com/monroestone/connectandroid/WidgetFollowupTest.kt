package com.monroestone.connectandroid

import org.junit.Assert.assertEquals
import org.junit.Test

class WidgetFollowupTest {
    @Test
    fun refreshesWhenWifiReturnsEvenIfAPortWasRemembered() {
        val remembered = Endpoint("192.0.2.10", 37001)
        assertEquals(WidgetFollowup.WAIT_FOR_WIFI, state(onWifi = false, endpoint = remembered).widgetFollowup())
        val verifying = state(onWifi = true, endpoint = remembered).forWidget(verifyPort = true)
        assertEquals(DebugState.On(null), verifying)
        assertEquals(WidgetFollowup.FIND_PORT, verifying.widgetFollowup())

        val found = state(onWifi = true, endpoint = Endpoint("192.0.2.10", 37002))
        assertEquals(found, found.forWidget(verifyPort = false))
        assertEquals(WidgetFollowup.NONE, found.widgetFollowup())
    }

    @Test
    fun waitsAgainIfWifiDropsBeforeTheRefresh() {
        assertEquals(WidgetFollowup.WAIT_FOR_WIFI, state(onWifi = false).forWidget(true).widgetFollowup())
        assertEquals(WidgetFollowup.FIND_PORT, state(onWifi = true).forWidget(true).widgetFollowup())
    }

    @Test
    fun doesNotWatchOrLookUpWhenDebuggingIsOffOrReconnecting() {
        assertEquals(WidgetFollowup.NONE, DebugState.Off.forWidget(true).widgetFollowup())
        assertEquals(WidgetFollowup.NONE, DebugState.Reconnecting.forWidget(true).widgetFollowup())
    }

    private fun state(onWifi: Boolean, endpoint: Endpoint? = null): DebugState = DebugState.from(
        canWriteSecureSettings = true,
        developerOptionsOn = true,
        wirelessDebuggingOn = true,
        endpoint = endpoint,
        onWifi = onWifi,
    )
}
