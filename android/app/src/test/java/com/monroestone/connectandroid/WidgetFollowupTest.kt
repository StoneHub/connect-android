package com.monroestone.connectandroid

import org.junit.Assert.assertEquals
import org.junit.Test

class WidgetFollowupTest {
    @Test
    fun refreshesWhenWifiReturnsEvenIfAPortWasRemembered() {
        val remembered = Endpoint("192.0.2.10", 37001)
        assertEquals(WidgetFollowup.WAIT_FOR_WIFI, state(onWifi = false, endpoint = remembered).widgetFollowup())
        assertEquals(WidgetFollowup.FIND_PORT, state(onWifi = true, endpoint = remembered).widgetFollowup(verifyPort = true))

        val found = state(onWifi = true, endpoint = Endpoint("192.0.2.10", 37002))
        assertEquals(WidgetFollowup.NONE, found.widgetFollowup())
    }

    @Test
    fun waitsAgainIfWifiDropsBeforeTheRefresh() {
        assertEquals(WidgetFollowup.WAIT_FOR_WIFI, state(onWifi = false).widgetFollowup(verifyPort = true))
        assertEquals(WidgetFollowup.FIND_PORT, state(onWifi = true).widgetFollowup(verifyPort = true))
    }

    @Test
    fun doesNotWatchOrLookUpWhenDebuggingIsOffOrReconnecting() {
        assertEquals(WidgetFollowup.NONE, DebugState.Off.widgetFollowup(verifyPort = true))
        assertEquals(WidgetFollowup.NONE, DebugState.Reconnecting.widgetFollowup(verifyPort = true))
    }

    private fun state(onWifi: Boolean, endpoint: Endpoint? = null): DebugState = DebugState.from(
        canWriteSecureSettings = true,
        developerOptionsOn = true,
        wirelessDebuggingOn = true,
        endpoint = endpoint,
        onWifi = onWifi,
    )
}
