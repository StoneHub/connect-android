package com.monroestone.connectandroid

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.SizeF
import android.view.View
import android.widget.RemoteViews
import androidx.core.content.ContextCompat

class DebugWidgetProvider : AppWidgetProvider() {

    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) {
        render(context, manager, ids)
        AdbSettingWatcher.schedule(context)
    }

    override fun onDisabled(context: Context) {
        WidgetWifiRefresh.cancel(context)
        if (!KeepAlive.isOn(context)) AdbSettingWatcher.cancel(context)
    }

    companion object {
        fun updateAll(context: Context, verifyPort: Boolean = false, onDone: () -> Unit = {}) {
            val app = context.applicationContext
            if (Looper.myLooper() != Looper.getMainLooper()) {
                Handler(Looper.getMainLooper()).post { updateAll(app, verifyPort, onDone) }
                return
            }
            val ids = Surfaces.widgetIds(app)
            if (ids.isEmpty()) return onDone()
            val manager = AppWidgetManager.getInstance(app)
            if (render(app, manager, ids, verifyPort) != WidgetFollowup.FIND_PORT) return onDone()
            PortFinder(app).findAsync {
                try {
                    val currentIds = Surfaces.widgetIds(app)
                    if (currentIds.isNotEmpty()) render(app, manager, currentIds)
                } finally {
                    onDone()
                }
            }
        }

        private fun render(
            context: Context,
            manager: AppWidgetManager,
            ids: IntArray,
            verifyPort: Boolean = false,
        ): WidgetFollowup {
            val state = WirelessDebugging(context).state().forWidget(verifyPort)
            val views = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                // Two cells only fit the reconnect button; the tile and the app still turn debugging off.
                RemoteViews(
                    mapOf(
                        SizeF(110f, 40f) to build(context, state, roomForOff = false),
                        SizeF(FULL_WIDTH_DP, 40f) to build(context, state, roomForOff = true),
                    ),
                )
            } else {
                build(context, state, roomForOff = true)
            }
            manager.updateAppWidget(ids, views)

            val followup = state.widgetFollowup()
            if (followup == WidgetFollowup.WAIT_FOR_WIFI) {
                WidgetWifiRefresh.arm(context)
            } else {
                WidgetWifiRefresh.cancel(context)
            }
            return followup
        }

        private fun build(context: Context, state: DebugState, roomForOff: Boolean): RemoteViews {
            val views = RemoteViews(context.packageName, R.layout.widget_debug)
            // Blue means a computer can connect now, not only that the switch is on.
            val ready = state is DebugState.On
            val foreground = ContextCompat.getColor(context, if (ready) R.color.on_accent else R.color.on_surface)
            val secondary = ContextCompat.getColor(
                context,
                if (ready) R.color.on_accent_secondary else R.color.on_surface_secondary,
            )
            val title = context.getString(title(state))
            val detail = detail(context, state)
            views.setInt(
                R.id.widgetRoot,
                "setBackgroundResource",
                if (ready) R.drawable.widget_background_on else R.drawable.widget_background,
            )
            views.setImageViewResource(
                R.id.widgetIcon,
                if (state.needsSetup) R.drawable.ic_adb_locked else R.drawable.ic_adb_wifi,
            )
            views.setInt(R.id.widgetIcon, "setColorFilter", foreground)
            views.setTextViewText(R.id.widgetTitle, title)
            views.setTextColor(R.id.widgetTitle, foreground)
            views.setTextViewText(R.id.widgetDetail, detail)
            views.setTextColor(R.id.widgetDetail, secondary)

            val canControl = WirelessDebugging(context).canWriteSecureSettings() && !state.needsSetup
            views.setContentDescription(
                R.id.widgetRoot,
                context.getString(
                    if (canControl) R.string.widget_content_description else R.string.widget_content_description_setup,
                    title,
                    detail,
                ),
            )
            views.setOnClickPendingIntent(
                R.id.widgetRoot,
                if (canControl) {
                    broadcast(context, ToggleReceiver.ACTION_RECONNECT)
                } else {
                    PendingIntent.getActivity(
                        context,
                        0,
                        Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                    )
                },
            )
            views.setViewVisibility(
                R.id.widgetOff,
                if (roomForOff && canControl && state.isOn) View.VISIBLE else View.GONE,
            )
            views.setInt(R.id.widgetOff, "setColorFilter", foreground)
            views.setOnClickPendingIntent(R.id.widgetOff, broadcast(context, ToggleReceiver.ACTION_TURN_OFF))
            return views
        }

        private fun title(state: DebugState): Int = when (state) {
            is DebugState.On -> if (state.endpoint != null) R.string.widget_title_ready else R.string.widget_title_on
            DebugState.Reconnecting -> R.string.state_reconnecting
            DebugState.NotAnswering -> R.string.state_not_answering
            DebugState.WaitingForWifi -> R.string.widget_title_on
            else -> R.string.widget_title_off
        }

        private fun detail(context: Context, state: DebugState): String = when (state) {
            is DebugState.On -> state.endpoint?.address ?: context.getString(R.string.widget_detail_finding_port)
            DebugState.Off -> context.getString(R.string.widget_detail_off)
            DebugState.Reconnecting -> context.getString(R.string.widget_detail_reconnecting)
            DebugState.NotAnswering -> context.getString(R.string.widget_detail_not_answering)
            else -> StateText(context).short(state)
        }

        private fun broadcast(context: Context, action: String): PendingIntent = PendingIntent.getBroadcast(
            context,
            0,
            Intent(context, ToggleReceiver::class.java).setAction(action),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        private const val FULL_WIDTH_DP = 180f
    }
}

internal enum class WidgetFollowup {
    NONE, WAIT_FOR_WIFI, FIND_PORT,
}

// An address from the previous network isn't ready to use until the lookup confirms it.
internal fun DebugState.forWidget(verifyPort: Boolean): DebugState =
    if (verifyPort && (this is DebugState.On || this == DebugState.NotAnswering)) DebugState.On(null) else this

internal fun DebugState.widgetFollowup(): WidgetFollowup = when (this) {
    DebugState.WaitingForWifi -> WidgetFollowup.WAIT_FOR_WIFI
    DebugState.NotAnswering -> WidgetFollowup.FIND_PORT
    is DebugState.On -> if (endpoint == null) WidgetFollowup.FIND_PORT else WidgetFollowup.NONE
    else -> WidgetFollowup.NONE
}
