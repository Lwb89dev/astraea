package com.example.astraea

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.TypedValue
import android.widget.RemoteViews
import es.antonborri.home_widget.HomeWidgetLaunchIntent
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Locale

/**
 * The home-screen agenda widgets: daily, weekly and monthly.
 *
 * These are standalone widgets, not shortcuts. Each is drawn natively
 * (RemoteViews + inline [RemoteViews.RemoteCollectionItems] on API 31+ or
 * [AstraeaWidgetService] on older Android, backed by [AstraeaWidgetData]) from
 * data the app published earlier, so Android can redraw them by itself — on
 * its periodic tick, when the date changes at midnight, on a timezone change,
 * or after a reboot — while Echoes Calendar isn't running.
 */
abstract class AstraeaWidgetProvider : AppWidgetProvider() {
    companion object {
        private const val ACTION_PREVIOUS = "com.example.astraea.widget.PREVIOUS"
        private const val ACTION_NEXT = "com.example.astraea.widget.NEXT"

        /**
         * Some third-party AppWidgetHost implementations (observed on
         * Lawnchair beta) briefly restore a stale cached RemoteViews snapshot
         * right after a click-triggered update. Keep a single debounced
         * per-widget reapply so rapid taps cancel stale callbacks rather than
         * racing each other.
         */
        private const val STUBBORN_REAPPLY_DELAY_MS = 350L
        private val mainHandler = Handler(Looper.getMainLooper())
        private val pendingReapplies = mutableMapOf<Int, PendingReapply>()

        private data class PendingReapply(
            val runnable: Runnable,
            val pendingResult: BroadcastReceiver.PendingResult,
        )

        private fun cancelPendingReapply(widgetId: Int) {
            pendingReapplies.remove(widgetId)?.let { old ->
                mainHandler.removeCallbacks(old.runnable)
                try {
                    old.pendingResult.finish()
                } catch (_: IllegalStateException) {
                    // Already finished.
                }
            }
        }
    }

    /** Which list/grid this widget shows — see [AstraeaWidgetService]. */
    abstract val widgetType: String

    /** Layout to inflate. */
    abstract val layoutId: Int

    /** The collection view inside [layoutId] that the factory feeds. */
    abstract val collectionViewId: Int

    /** Design-time size (dp) this widget's text sizes were chosen at; the
     *  current size vs. this base is what scales the text on resize. Matches
     *  minWidth/minHeight in the appwidget-info XML. */
    abstract val baseWidthDp: Float
    abstract val baseHeightDp: Float

    /**
     * How far PREVIOUS/NEXT may move, in this widget's own offset unit
     * (days/weeks/months). Must track HomeWidgetService's cache window
     * (currently 92 days back, 185 days forward) converted to that unit.
     */
    abstract val maxPastOffset: Int
    abstract val maxFutureOffset: Int

    /** Header text, recomputed at every draw (never baked in by the app). */
    abstract fun headerText(offset: Int): String

    /** Extra per-subclass scaling (e.g. the month grid's weekday strip). */
    open fun applyScale(views: RemoteViews, scale: Float) {}

    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        appWidgetIds.forEach { widgetId ->
            updateSingleWidget(context, appWidgetManager, widgetId)
        }
    }

    private fun updateSingleWidget(
        context: Context,
        appWidgetManager: AppWidgetManager,
        widgetId: Int,
    ) {
        // Persist the widget's current size so the factories (which have
        // no access to the widget options) can scale their rows too.
        val options = appWidgetManager.getAppWidgetOptions(widgetId)
        val landscape = context.resources.configuration.orientation == Configuration.ORIENTATION_LANDSCAPE
        val widthKey = if (landscape) AppWidgetManager.OPTION_APPWIDGET_MAX_WIDTH
            else AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH
        val heightKey = if (landscape) AppWidgetManager.OPTION_APPWIDGET_MIN_HEIGHT
            else AppWidgetManager.OPTION_APPWIDGET_MAX_HEIGHT
        val widthDp = options.getInt(widthKey)
        val heightDp = options.getInt(heightKey)
        if (widthDp > 0 && heightDp > 0) {
            AstraeaWidgetData.saveWidgetSize(context, widgetId, widthDp, heightDp)
        }
        val scale = AstraeaWidgetData.widgetScale(context, widgetId, baseWidthDp, baseHeightDp)

        val views = RemoteViews(context.packageName, layoutId)
        val offset = AstraeaWidgetData.periodOffset(context, widgetId)
        val accent = AstraeaWidgetData.widgetAccent(context, widgetId)
        views.setInt(R.id.widget_add, "setBackgroundResource", accent.addBackground)
        views.setTextViewText(R.id.widget_header, headerText(offset))
        views.setTextViewTextSize(R.id.widget_header, TypedValue.COMPLEX_UNIT_SP, 13f * scale)
        views.setTextViewTextSize(R.id.widget_empty, TypedValue.COMPLEX_UNIT_SP, 12f * scale)
        applyScale(views, scale)

        views.setOnClickPendingIntent(
            R.id.widget_previous,
            navigationIntent(context, widgetId, ACTION_PREVIOUS),
        )
        views.setOnClickPendingIntent(
            R.id.widget_next,
            navigationIntent(context, widgetId, ACTION_NEXT),
        )

        // On Android 12+ (API 31+), embed the collection items directly into
        // the same RemoteViews Parcel as the header text. That makes the month
        // title and month grid update atomically in a single updateAppWidget()
        // call, eliminating the split-brain bug where the grid scrolled via
        // notifyAppWidgetViewDataChanged() while the header stayed on the
        // previous month.
        val inlineItems = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            AstraeaWidgetItems.buildCollectionItems(
                context = context,
                widgetId = widgetId,
                widgetType = widgetType,
                offset = offset,
                scale = scale,
                accent = accent,
            )
        } else {
            null
        }

        if (inlineItems != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            views.setRemoteAdapter(collectionViewId, inlineItems)
        } else {
            val serviceIntent = Intent(context, AstraeaWidgetService::class.java).apply {
                putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, widgetId)
                putExtra(AstraeaWidgetService.EXTRA_TYPE, widgetType)
                data = Uri.parse(toUri(Intent.URI_INTENT_SCHEME))
            }
            @Suppress("DEPRECATION")
            views.setRemoteAdapter(collectionViewId, serviceIntent)
        }
        views.setEmptyView(collectionViewId, R.id.widget_empty)

        // "+" → new event. A complete URI, so this one can stay immutable.
        views.setOnClickPendingIntent(
            R.id.widget_add,
            HomeWidgetLaunchIntent.getActivity(
                context,
                MainActivity::class.java,
                Uri.parse("${AstraeaWidgetService.URI_SCHEME}://${AstraeaWidgetService.HOST_NEW_EVENT}"),
            ),
        )

        // Header (and the empty state behind it) → just open the app.
        views.setOnClickPendingIntent(
            R.id.widget_header,
            HomeWidgetLaunchIntent.getActivity(context, MainActivity::class.java),
        )

        val templateIntent = Intent(context, MainActivity::class.java).apply {
            action = HomeWidgetLaunchIntent.HOME_WIDGET_LAUNCH_ACTION
        }
        val template = PendingIntent.getActivity(
            context,
            1,
            templateIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE,
        )
        views.setPendingIntentTemplate(collectionViewId, template)

        appWidgetManager.updateAppWidget(widgetId, views)
        if (inlineItems == null) {
            @Suppress("DEPRECATION")
            appWidgetManager.notifyAppWidgetViewDataChanged(widgetId, collectionViewId)
        }
    }

    /**
     * Fired by the launcher when the user long-presses and drags the resize
     * handles. Re-running [onUpdate] re-reads the new size, rescales the
     * header, and redraws the collection at the new scale.
     */
    override fun onAppWidgetOptionsChanged(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetId: Int,
        newOptions: Bundle,
    ) {
        super.onAppWidgetOptionsChanged(context, appWidgetManager, appWidgetId, newOptions)
        onUpdate(context, appWidgetManager, intArrayOf(appWidgetId))
    }

    /** Drop the persisted size of widgets removed from the home screen. */
    override fun onDeleted(context: Context, appWidgetIds: IntArray) {
        super.onDeleted(context, appWidgetIds)
        appWidgetIds.forEach { widgetId ->
            cancelPendingReapply(widgetId)
            AstraeaWidgetData.clearWidgetSize(context, widgetId)
        }
    }

    /**
     * Redraws on the broadcasts that invalidate a calendar view but that the
     * app can't announce, because it may well not be running: midnight rollover,
     * a timezone change, and the manual/periodic update.
     */
    override fun onReceive(context: Context, intent: Intent) {
        super.onReceive(context, intent)
        when (intent.action) {
            ACTION_PREVIOUS, ACTION_NEXT -> {
                val widgetId = intent.getIntExtra(
                    AppWidgetManager.EXTRA_APPWIDGET_ID,
                    AppWidgetManager.INVALID_APPWIDGET_ID,
                )
                val manager = AppWidgetManager.getInstance(context)
                val ownedIds = manager.getAppWidgetIds(ComponentName(context, javaClass))
                if (widgetId in ownedIds) {
                    AstraeaWidgetData.changePeriodOffset(
                        context,
                        widgetId,
                        if (intent.action == ACTION_PREVIOUS) -1 else 1,
                        minOffset = -maxPastOffset,
                        maxOffset = maxFutureOffset,
                    )
                    updateSingleWidget(context, manager, widgetId)

                    // Cancel any stale delayed reapply from an earlier tap on
                    // the same widget so rapid taps never race or leak goAsync().
                    cancelPendingReapply(widgetId)
                    val pending = goAsync()
                    val appContext = context.applicationContext
                    val reapply = Runnable {
                        pendingReapplies.remove(widgetId)
                        try {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                                // Atomic header + collection reapply (no RemoteViewsService race).
                                updateSingleWidget(appContext, manager, widgetId)
                            } else {
                                // On pre-API 31, update only the header text so we
                                // don't re-trigger setRemoteAdapter / factory rebind.
                                val currentOffset = AstraeaWidgetData.periodOffset(appContext, widgetId)
                                val headerOnly = RemoteViews(appContext.packageName, layoutId).apply {
                                    setTextViewText(R.id.widget_header, headerText(currentOffset))
                                }
                                manager.partiallyUpdateAppWidget(widgetId, headerOnly)
                            }
                        } finally {
                            try {
                                pending.finish()
                            } catch (_: IllegalStateException) {
                                // Already finished.
                            }
                        }
                    }
                    pendingReapplies[widgetId] = PendingReapply(reapply, pending)
                    mainHandler.postDelayed(reapply, STUBBORN_REAPPLY_DELAY_MS)
                }
            }
            Intent.ACTION_DATE_CHANGED,
            Intent.ACTION_TIMEZONE_CHANGED,
            Intent.ACTION_TIME_CHANGED,
            -> {
                val manager = AppWidgetManager.getInstance(context)
                val ids = manager.getAppWidgetIds(ComponentName(context, javaClass))
                if (ids.isNotEmpty()) onUpdate(context, manager, ids)
            }
        }
    }

    private fun navigationIntent(
        context: Context,
        widgetId: Int,
        actionName: String,
    ): PendingIntent {
        val intent = Intent(context, javaClass).apply {
            action = actionName
            putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, widgetId)
            data = Uri.parse("astraea-widget://navigate/$widgetId/${actionName.substringAfterLast('.')}")
        }
        return PendingIntent.getBroadcast(
            context,
            widgetId,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }
}

class AstraeaDayWidgetProvider : AstraeaWidgetProvider() {
    override val widgetType = AstraeaWidgetService.TYPE_DAY
    override val layoutId = R.layout.astraea_widget_list
    override val collectionViewId = R.id.widget_list
    override val baseWidthDp = 250f
    override val baseHeightDp = 110f
    // Matches HomeWidgetService's cache window exactly: this offset is
    // already in days.
    override val maxPastOffset = 92
    override val maxFutureOffset = 185

    override fun headerText(offset: Int): String =
        SimpleDateFormat("EEEE d MMMM", Locale.getDefault())
            .format(AstraeaWidgetData.startOfToday(offset).time)
            .replaceFirstChar { if (it.isLowerCase()) it.titlecase(Locale.getDefault()) else it.toString() }
}

class AstraeaWeekWidgetProvider : AstraeaWidgetProvider() {
    override val widgetType = AstraeaWidgetService.TYPE_WEEK
    override val layoutId = R.layout.astraea_widget_list
    override val collectionViewId = R.id.widget_list
    override val baseWidthDp = 250f
    override val baseHeightDp = 150f
    // 92/185 days, in weeks.
    override val maxPastOffset = 13
    override val maxFutureOffset = 26

    override fun headerText(offset: Int): String {
        val start = AstraeaWidgetData.startOfWeek(offset)
        val end = (start.clone() as Calendar).apply { add(Calendar.DAY_OF_YEAR, 6) }
        val dayOnly = SimpleDateFormat("d", Locale.getDefault())
        val dayMonth = SimpleDateFormat("d MMM", Locale.getDefault())
        return "${dayOnly.format(start.time)} – ${dayMonth.format(end.time)}"
    }
}

class AstraeaMonthWidgetProvider : AstraeaWidgetProvider() {
    override val widgetType = AstraeaWidgetService.TYPE_MONTH
    override val layoutId = R.layout.astraea_widget_month
    override val collectionViewId = R.id.widget_grid
    override val baseWidthDp = 250f
    override val baseHeightDp = 180f
    // 92/185 days, in months.
    override val maxPastOffset = 3
    override val maxFutureOffset = 6

    override fun headerText(offset: Int): String =
        SimpleDateFormat("LLLL y", Locale.getDefault())
            .format(AstraeaWidgetData.startOfMonth(offset).time)
            .replaceFirstChar { if (it.isLowerCase()) it.titlecase(Locale.getDefault()) else it.toString() }

    private val weekdayIds = intArrayOf(
        R.id.weekday_mon, R.id.weekday_tue, R.id.weekday_wed, R.id.weekday_thu,
        R.id.weekday_fri, R.id.weekday_sat, R.id.weekday_sun,
    )

    override fun applyScale(views: RemoteViews, scale: Float) {
        weekdayIds.forEach {
            views.setTextViewTextSize(it, TypedValue.COMPLEX_UNIT_SP, 9f * scale)
        }
    }
}
