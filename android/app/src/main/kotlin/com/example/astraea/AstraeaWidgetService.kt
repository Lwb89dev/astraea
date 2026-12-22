package com.example.astraea

import android.appwidget.AppWidgetManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.util.TypedValue
import android.view.View
import android.widget.RemoteViews
import android.widget.RemoteViewsService
import androidx.annotation.RequiresApi
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Locale

/**
 * Feeds the widgets' collection views. One service serves all three widget
 * types, selected by [EXTRA_TYPE] on the intent.
 *
 * On Android 12+ (API 31+), [AstraeaWidgetItems.buildCollectionItems] builds
 * the exact same item RemoteViews inline so [AstraeaWidgetProvider] can attach
 * them atomically to the same RemoteViews as the header — eliminating the
 * header/grid desync race between `updateAppWidget` and
 * `notifyAppWidgetViewDataChanged`. Pre-API 31 devices (and oversized
 * day/week lists above [AstraeaWidgetItems.MAX_INLINE_ITEMS]) continue to use
 * this RemoteViewsService transparently.
 */
class AstraeaWidgetService : RemoteViewsService() {
    companion object {
        const val EXTRA_TYPE = "astraea_widget_type"
        const val TYPE_DAY = "day"
        const val TYPE_WEEK = "week"
        const val TYPE_MONTH = "month"

        /** Deep links back into the app; mirrored in HomeWidgetService (Dart). */
        const val URI_SCHEME = "astraea"
        const val HOST_NEW_EVENT = "new-event"
        const val HOST_EVENT = "event"
    }

    override fun onGetViewFactory(intent: Intent): RemoteViewsFactory {
        val widgetId = intent.getIntExtra(
            AppWidgetManager.EXTRA_APPWIDGET_ID,
            AppWidgetManager.INVALID_APPWIDGET_ID,
        )
        return when (intent.getStringExtra(EXTRA_TYPE)) {
            TYPE_WEEK -> WeekAgendaFactory(applicationContext, widgetId)
            TYPE_MONTH -> MonthGridFactory(applicationContext, widgetId)
            else -> DayAgendaFactory(applicationContext, widgetId)
        }
    }
}

/**
 * Shared item builders used by both the inline API 31+ [RemoteViews.RemoteCollectionItems]
 * path and the legacy [RemoteViewsService.RemoteViewsFactory] path so every
 * widget renders identically regardless of Android version.
 */
internal object AstraeaWidgetItems {
    /**
     * Keep inline RemoteCollectionItems comfortably below the Binder transaction
     * limit. Month grids always have 28–42 cells, so they always take the
     * atomic inline path; day/week lists with more than 60 events fall back to
     * [AstraeaWidgetService].
     */
    const val MAX_INLINE_ITEMS = 60

    /** [day] is null for the blank leading/trailing cells around the month. */
    data class MonthCell(val day: Int?, val isToday: Boolean, val firstEventId: String?)

    /**
     * Encodes the period [offset] into every collection item's id so two
     * consecutive periods with identical item counts (e.g. two 35-cell months)
     * never collide in the host's adapter cache.
     */
    fun itemId(offset: Int, position: Int): Long =
        ((offset.toLong() + 10_000L) shl 16) or (position.toLong() and 0xFFFFL)

    fun dayRows(context: Context, offset: Int): List<WidgetEvent> =
        AstraeaWidgetData.eventsOn(
            AstraeaWidgetData.loadEvents(context),
            AstraeaWidgetData.startOfToday(offset),
        )

    fun weekRows(context: Context, offset: Int): List<WidgetEvent> {
        val start = AstraeaWidgetData.startOfWeek(offset)
        val end = (start.clone() as Calendar).apply { add(Calendar.DAY_OF_YEAR, 7) }
        return AstraeaWidgetData.eventsBetween(AstraeaWidgetData.loadEvents(context), start, end)
    }

    fun monthCells(context: Context, offset: Int): List<MonthCell> {
        val events = AstraeaWidgetData.loadEvents(context)
        val monthStart = AstraeaWidgetData.startOfMonth(offset)
        val today = Calendar.getInstance()
        val isCurrentMonth = monthStart.get(Calendar.MONTH) == today.get(Calendar.MONTH) &&
            monthStart.get(Calendar.YEAR) == today.get(Calendar.YEAR)
        val daysInMonth = monthStart.getActualMaximum(Calendar.DAY_OF_MONTH)
        // Blank cells before the 1st, with the week starting on Monday.
        val leading = (monthStart.get(Calendar.DAY_OF_WEEK) + 5) % 7

        val firstEventByDay = mutableMapOf<Int, String>()
        for (day in 1..daysInMonth) {
            val dayCalendar = (monthStart.clone() as Calendar).apply {
                set(Calendar.DAY_OF_MONTH, day)
            }
            AstraeaWidgetData.eventsOn(events, dayCalendar).firstOrNull()?.let {
                firstEventByDay[day] = it.id
            }
        }

        val populated = (0 until leading).map { MonthCell(null, false, null) } +
            (1..daysInMonth).map { day ->
                MonthCell(
                    day = day,
                    isToday = isCurrentMonth && day == today.get(Calendar.DAY_OF_MONTH),
                    firstEventId = firstEventByDay[day],
                )
            }
        val trailing = (7 - populated.size % 7) % 7
        return populated + (0 until trailing).map { MonthCell(null, false, null) }
    }

    fun dayItemView(context: Context, event: WidgetEvent, scale: Float): RemoteViews =
        agendaRow(context, event, formatTime(event), scale)

    fun weekItemView(context: Context, event: WidgetEvent, scale: Float): RemoteViews {
        val weekday = SimpleDateFormat("EEE", Locale.getDefault()).format(event.startCalendar().time)
        return agendaRow(context, event, "$weekday ${formatTime(event)}", scale)
    }

    fun monthCellView(
        context: Context,
        widgetId: Int,
        cell: MonthCell,
        totalCells: Int,
        scale: Float,
        accent: WidgetAccent,
    ): RemoteViews {
        val canGrowBox = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S
        val textScale = if (canGrowBox) scale else scale.coerceAtMost(1.2f)
        val rowCount = (totalCells / 7).coerceAtLeast(1)
        val widgetHeight = AstraeaWidgetData.widgetHeight(context, widgetId, 180)
        // Root padding + header + weekday strip + margins consume roughly 70dp.
        val cellHeight = ((widgetHeight - 70f) / rowCount).coerceIn(24f, 72f)

        return RemoteViews(context.packageName, R.layout.astraea_widget_month_cell).apply {
            setTextViewTextSize(R.id.cell_day, TypedValue.COMPLEX_UNIT_SP, 10f * textScale)
            if (canGrowBox) {
                setViewLayoutHeight(R.id.cell_root, cellHeight, TypedValue.COMPLEX_UNIT_DIP)
                setViewLayoutWidth(R.id.cell_day, 18f * scale, TypedValue.COMPLEX_UNIT_DIP)
                setViewLayoutHeight(R.id.cell_day, 18f * scale, TypedValue.COMPLEX_UNIT_DIP)
            }
            if (cell.day == null) {
                setTextViewText(R.id.cell_day, "")
                setViewVisibility(R.id.cell_dot, View.INVISIBLE)
                setInt(R.id.cell_day, "setBackgroundResource", 0)
            } else {
                setTextViewText(R.id.cell_day, cell.day.toString())
                if (cell.firstEventId != null) {
                    setImageViewResource(R.id.cell_dot, accent.dot)
                    setViewVisibility(R.id.cell_dot, View.VISIBLE)
                } else {
                    setViewVisibility(R.id.cell_dot, View.INVISIBLE)
                }
                if (cell.isToday) {
                    setInt(R.id.cell_day, "setBackgroundResource", accent.dayBackground)
                    setTextColor(R.id.cell_day, 0xFF161A2E.toInt())
                } else {
                    setInt(R.id.cell_day, "setBackgroundResource", 0)
                    setTextColor(R.id.cell_day, 0xFFFFFFFF.toInt())
                }
                setOnClickFillInIntent(
                    R.id.cell_root,
                    cell.firstEventId?.let { openEventIntent(it) } ?: Intent(),
                )
            }
        }
    }

    /**
     * Builds inline [RemoteViews.RemoteCollectionItems] for API 31+, or returns
     * `null` if the list exceeds [MAX_INLINE_ITEMS] and should fall back to
     * [AstraeaWidgetService].
     */
    @RequiresApi(Build.VERSION_CODES.S)
    fun buildCollectionItems(
        context: Context,
        widgetId: Int,
        widgetType: String,
        offset: Int,
        scale: Float,
        accent: WidgetAccent,
    ): RemoteViews.RemoteCollectionItems? {
        val builder = RemoteViews.RemoteCollectionItems.Builder()
            .setHasStableIds(false)
            .setViewTypeCount(1)
        when (widgetType) {
            AstraeaWidgetService.TYPE_MONTH -> {
                val cells = monthCells(context, offset)
                cells.forEachIndexed { index, cell ->
                    builder.addItem(
                        itemId(offset, index),
                        monthCellView(context, widgetId, cell, cells.size, scale, accent),
                    )
                }
            }
            AstraeaWidgetService.TYPE_WEEK -> {
                val rows = weekRows(context, offset)
                if (rows.size > MAX_INLINE_ITEMS) return null
                rows.forEachIndexed { index, event ->
                    builder.addItem(itemId(offset, index), weekItemView(context, event, scale))
                }
            }
            else -> {
                val rows = dayRows(context, offset)
                if (rows.size > MAX_INLINE_ITEMS) return null
                rows.forEachIndexed { index, event ->
                    builder.addItem(itemId(offset, index), dayItemView(context, event, scale))
                }
            }
        }
        return builder.build()
    }
}

/** The fill-in intent that opens one event's details. */
private fun openEventIntent(eventId: String): Intent = Intent().apply {
    data = Uri.Builder()
        .scheme(AstraeaWidgetService.URI_SCHEME)
        .authority(AstraeaWidgetService.HOST_EVENT)
        .appendQueryParameter("id", eventId)
        .build()
}

/**
 * Builds one agenda row, text sized by [scale] (the widget's current size vs.
 * its base — see [AstraeaWidgetData.widgetScale]). The colour bar's height can
 * only follow along on API 31+, where RemoteViews gained setViewLayoutHeight;
 * below that it stays at its layout size, which reads fine.
 */
private fun agendaRow(context: Context, event: WidgetEvent, timeLabel: String, scale: Float): RemoteViews =
    RemoteViews(context.packageName, R.layout.astraea_widget_item).apply {
        setInt(R.id.item_color, "setBackgroundColor", event.color)
        setTextViewText(R.id.item_time, timeLabel)
        setTextViewText(
            R.id.item_title,
            event.title.ifEmpty { context.getString(R.string.astraea_widget_untitled) },
        )
        setTextViewTextSize(R.id.item_time, TypedValue.COMPLEX_UNIT_SP, 11f * scale)
        setTextViewTextSize(R.id.item_title, TypedValue.COMPLEX_UNIT_SP, 12f * scale)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            setViewLayoutHeight(R.id.item_color, 14f * scale, TypedValue.COMPLEX_UNIT_DIP)
        }
        setOnClickFillInIntent(R.id.item_root, openEventIntent(event.id))
    }

/** Today's events, one row each. */
private class DayAgendaFactory(
    private val context: Context,
    private val widgetId: Int,
) : RemoteViewsService.RemoteViewsFactory {
    private var rows: List<WidgetEvent> = emptyList()
    private var scale = 1f
    private var offset = 0

    override fun onCreate() {}

    override fun onDataSetChanged() {
        offset = AstraeaWidgetData.periodOffset(context, widgetId)
        rows = AstraeaWidgetItems.dayRows(context, offset)
        scale = AstraeaWidgetData.widgetScale(context, widgetId, 250f, 110f)
    }

    override fun onDestroy() { rows = emptyList() }
    override fun getCount() = rows.size
    override fun getLoadingView(): RemoteViews? = null
    override fun getViewTypeCount() = 1
    override fun getItemId(position: Int) = AstraeaWidgetItems.itemId(offset, position)
    override fun hasStableIds() = false

    override fun getViewAt(position: Int): RemoteViews =
        AstraeaWidgetItems.dayItemView(context, rows[position], scale)
}

/** This week, Monday–Sunday: one row per event, prefixed with its weekday. */
private class WeekAgendaFactory(
    private val context: Context,
    private val widgetId: Int,
) : RemoteViewsService.RemoteViewsFactory {
    private var rows: List<WidgetEvent> = emptyList()
    private var scale = 1f
    private var offset = 0

    override fun onCreate() {}

    override fun onDataSetChanged() {
        offset = AstraeaWidgetData.periodOffset(context, widgetId)
        rows = AstraeaWidgetItems.weekRows(context, offset)
        scale = AstraeaWidgetData.widgetScale(context, widgetId, 250f, 150f)
    }

    override fun onDestroy() { rows = emptyList() }
    override fun getCount() = rows.size
    override fun getLoadingView(): RemoteViews? = null
    override fun getViewTypeCount() = 1
    override fun getItemId(position: Int) = AstraeaWidgetItems.itemId(offset, position)
    override fun hasStableIds() = false

    override fun getViewAt(position: Int): RemoteViews =
        AstraeaWidgetItems.weekItemView(context, rows[position], scale)
}

/**
 * The current month as a 7-column grid. A month view can't show titles at
 * widget size, so it shows density instead — a dot under each day that has
 * events, with today highlighted. Tapping a day opens its first event, if any.
 */
private class MonthGridFactory(
    private val context: Context,
    private val widgetId: Int,
) : RemoteViewsService.RemoteViewsFactory {
    private var cells: List<AstraeaWidgetItems.MonthCell> = emptyList()
    private var scale = 1f
    private var offset = 0
    private var accent = WidgetAccent.BITCOIN

    override fun onCreate() {}

    override fun onDataSetChanged() {
        scale = AstraeaWidgetData.widgetScale(context, widgetId, 250f, 180f)
        accent = AstraeaWidgetData.widgetAccent(context, widgetId)
        offset = AstraeaWidgetData.periodOffset(context, widgetId)
        cells = AstraeaWidgetItems.monthCells(context, offset)
    }

    override fun onDestroy() { cells = emptyList() }
    override fun getCount() = cells.size
    override fun getLoadingView(): RemoteViews? = null
    override fun getViewTypeCount() = 1
    override fun getItemId(position: Int) = AstraeaWidgetItems.itemId(offset, position)
    override fun hasStableIds() = false

    override fun getViewAt(position: Int): RemoteViews =
        AstraeaWidgetItems.monthCellView(context, widgetId, cells[position], cells.size, scale, accent)
}

/** "13:00", or a bullet for an all-day event. */
private fun formatTime(event: WidgetEvent): String =
    if (event.isAllDay) "•" else SimpleDateFormat("HH:mm", Locale.getDefault()).format(event.startCalendar().time)
