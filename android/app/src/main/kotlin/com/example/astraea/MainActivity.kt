package com.example.astraea

import android.Manifest
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PersistableBundle
import android.provider.CalendarContract
import android.provider.CalendarContract.Events
import android.provider.CalendarContract.Reminders
import android.view.WindowManager
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.Result
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    companion object {
        private const val PRIVACY_CHANNEL = "com.example.astraea/privacy"
        private const val KAIROS_CHANNEL = "com.example.astraea/kairos"
        private const val PLACES_CHANNEL = "com.example.astraea/places"
        private const val ROADSTR_PACKAGE = "app.roadstr"
        // Keep these values identical to Kairos' explicit app-to-app intent.
        private const val KAIROS_ACTION = "dev.echoes.astraea.action.LOCAL_SYNC"
        private const val KAIROS_PAYLOAD_EXTRA = "dev.echoes.astraea.extra.PAYLOAD"
        // Accepted for one transition cycle so an older Kairos build can still
        // deliver a task after Astraea is upgraded first.
        private const val LEGACY_KAIROS_ACTION =
            "com.example.astraea.action.IMPORT_KAIROS_TASK"
        private const val LEGACY_KAIROS_PAYLOAD_EXTRA =
            "com.example.astraea.extra.KAIROS_TASK"
        private const val MAX_KAIROS_PAYLOAD_BYTES = 64 * 1024
        private const val SENSITIVE_CLIPBOARD_FLAG = "android.content.extra.IS_SENSITIVE"
        // Import from the calendars already on the phone. Keep the channel name
        // identical to lib/services/device_calendar_service.dart.
        private const val DEVICE_CALENDAR_CHANNEL = "com.example.astraea/device_calendar"
        private const val REQUEST_READ_CALENDAR = 7301
        private const val MAX_DEVICE_EVENTS = 20_000
        private const val STATUS_CANCELED = 2
    }

    private val calendarExecutor: ExecutorService = Executors.newSingleThreadExecutor()
    private var pendingCalendarPermission: Result? = null

    private var kairosChannel: MethodChannel? = null
    private var kairosDartReady = false
    private var pendingKairosTask: String? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PRIVACY_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setSecure" -> {
                        val secure = call.arguments as? Boolean ?: false
                        if (secure) {
                            window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        } else {
                            window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        }
                        result.success(null)
                    }
                    "copySensitive" -> {
                        val value = call.arguments as? String
                        if (value == null) {
                            result.error("invalid_argument", "Expected text to copy", null)
                        } else {
                            copySensitive(value)
                            result.success(null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PLACES_CHANNEL)
            .setMethodCallHandler { call, result -> openPlace(call, result) }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, DEVICE_CALENDAR_CHANNEL)
            .setMethodCallHandler { call, result -> handleDeviceCalendar(call, result) }

        kairosChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, KAIROS_CHANNEL)
        kairosChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "ready" -> {
                    kairosDartReady = true
                    deliverPendingKairosTask()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        queueKairosIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        queueKairosIntent(intent)
    }

    // ── Device calendars (import) ────────────────────────────────────────
    //
    // Read-only access to Android's calendar provider, which is where Google,
    // DAVx5/Nextcloud and local calendar apps keep their events. Nothing is
    // written back, and nothing leaves the device here: Dart turns the rows
    // into events stored locally. READ_CALENDAR is requested only when the user
    // chooses to import.

    private fun handleDeviceCalendar(call: MethodCall, result: Result) {
        when (call.method) {
            "hasPermission" -> result.success(hasCalendarPermission())
            "requestPermission" -> requestCalendarPermission(result)
            "calendars" -> withCalendarPermission(result) { listDeviceCalendars() }
            "events" -> {
                val ids = call.argument<List<String>>("calendarIds").orEmpty()
                val limit = (call.argument<Int>("limit") ?: MAX_DEVICE_EVENTS)
                    .coerceIn(1, MAX_DEVICE_EVENTS)
                withCalendarPermission(result) { readDeviceEvents(ids, limit) }
            }
            else -> result.notImplemented()
        }
    }

    private fun hasCalendarPermission(): Boolean {
        // Before Android 6 permissions are granted at install time.
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        return checkSelfPermission(Manifest.permission.READ_CALENDAR) ==
            PackageManager.PERMISSION_GRANTED
    }

    private fun requestCalendarPermission(result: Result) {
        if (hasCalendarPermission()) {
            result.success(true)
            return
        }
        if (pendingCalendarPermission != null) {
            result.error("busy", "A permission request is already open", null)
            return
        }
        pendingCalendarPermission = result
        requestPermissions(arrayOf(Manifest.permission.READ_CALENDAR), REQUEST_READ_CALENDAR)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (requestCode == REQUEST_READ_CALENDAR) {
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            pendingCalendarPermission?.success(granted)
            pendingCalendarPermission = null
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    /** Runs [work] off the main thread. Errors report the exception class only:
     *  a message could quote a title or a location from the user's calendar. */
    private fun withCalendarPermission(result: Result, work: () -> Any) {
        if (!hasCalendarPermission()) {
            result.error("permission_denied", "Calendar permission not granted", null)
            return
        }
        calendarExecutor.execute {
            try {
                val value = work()
                runOnUiThread { result.success(value) }
            } catch (e: SecurityException) {
                runOnUiThread {
                    result.error("permission_denied", "Calendar permission not granted", null)
                }
            } catch (e: Exception) {
                runOnUiThread { result.error("read_failed", e.javaClass.simpleName, null) }
            }
        }
    }

    private fun listDeviceCalendars(): List<Map<String, Any?>> {
        val projection = arrayOf(
            CalendarContract.Calendars._ID,
            CalendarContract.Calendars.CALENDAR_DISPLAY_NAME,
            CalendarContract.Calendars.ACCOUNT_NAME,
            CalendarContract.Calendars.CALENDAR_COLOR,
            CalendarContract.Calendars.VISIBLE,
        )
        val out = ArrayList<Map<String, Any?>>()
        contentResolver.query(
            CalendarContract.Calendars.CONTENT_URI,
            projection,
            null,
            null,
            "${CalendarContract.Calendars.ACCOUNT_NAME} ASC, " +
                "${CalendarContract.Calendars.CALENDAR_DISPLAY_NAME} ASC",
        )?.use { cursor ->
            while (cursor.moveToNext()) {
                val id = cursor.getLong(0)
                out.add(
                    mapOf(
                        "id" to id,
                        "name" to cursor.getString(1),
                        "account" to cursor.getString(2),
                        "color" to cursor.getInt(3),
                        "visible" to (cursor.getInt(4) == 1),
                        "eventCount" to countDeviceEvents(id),
                    ),
                )
            }
        }
        return out
    }

    /** Events that would be imported: not deleted, not a cancelled occurrence. */
    private fun countDeviceEvents(calendarId: Long): Int {
        contentResolver.query(
            CalendarContract.Events.CONTENT_URI,
            arrayOf(CalendarContract.Events._ID),
            "${CalendarContract.Events.CALENDAR_ID} = ? AND ${CalendarContract.Events.DELETED} = 0 " +
                "AND (${CalendarContract.Events.STATUS} IS NULL " +
                "OR ${CalendarContract.Events.STATUS} != $STATUS_CANCELED)",
            arrayOf(calendarId.toString()),
            null,
        )?.use { return it.count }
        return 0
    }

    private fun readDeviceEvents(calendarIds: List<String>, limit: Int): Map<String, Any?> {
        val ids = calendarIds.mapNotNull { it.toLongOrNull() }.distinct()
        if (ids.isEmpty()) return mapOf("rows" to emptyList<Any>(), "truncated" to false)

        val reminders = loadDeviceReminders()
        val projection = arrayOf(
            Events._ID, Events.CALENDAR_ID, Events.ACCOUNT_NAME, Events.ACCOUNT_TYPE, Events._SYNC_ID,
            Events.TITLE, Events.DESCRIPTION, Events.EVENT_LOCATION, Events.DTSTART, Events.DTEND, Events.DURATION,
            Events.ALL_DAY, Events.EVENT_TIMEZONE, Events.RRULE, Events.RDATE, Events.EXDATE, Events.EXRULE, Events.STATUS,
            Events.ORIGINAL_SYNC_ID, Events.ORIGINAL_INSTANCE_TIME, Events.EVENT_COLOR, Events.CALENDAR_COLOR,
        )
        val placeholders = ids.joinToString(",") { "?" }
        val rows = ArrayList<Map<String, Any?>>()
        var truncated = false
        contentResolver.query(
            Events.CONTENT_URI,
            projection,
            "${Events.CALENDAR_ID} IN ($placeholders) AND ${Events.DELETED} = 0",
            ids.map { it.toString() }.toTypedArray(),
            "${Events.DTSTART} ASC",
        )?.use { c ->
            fun str(i: Int): String? = if (c.isNull(i)) null else c.getString(i)
            fun long(i: Int): Long? = if (c.isNull(i)) null else c.getLong(i)
            fun int(i: Int): Int? = if (c.isNull(i)) null else c.getInt(i)
            while (c.moveToNext()) {
                if (rows.size >= limit) {
                    truncated = true
                    break
                }
                val id = c.getLong(0)
                rows.add(
                    mapOf(
                        "id" to id,
                        "calendarId" to c.getLong(1),
                        "accountName" to str(2),
                        "accountType" to str(3),
                        "syncId" to str(4),
                        "title" to str(5),
                        "description" to str(6),
                        "location" to str(7),
                        "start" to long(8),
                        "end" to long(9),
                        "duration" to str(10),
                        "allDay" to (int(11) ?: 0),
                        "timezone" to str(12),
                        "rrule" to str(13),
                        "rdate" to str(14),
                        "exdate" to str(15),
                        "exrule" to str(16),
                        "status" to int(17),
                        "originalSyncId" to str(18),
                        "originalInstanceTime" to long(19),
                        "color" to (int(20) ?: int(21)),
                        "reminders" to (reminders[id] ?: emptyList<Int>()),
                    ),
                )
            }
        }
        return mapOf("rows" to rows, "truncated" to truncated)
    }

    /** Lead times in minutes per event id. Only pop-up style reminders: an
     *  email or SMS reminder is not something Astraea can raise. A negative
     *  value means "the calendar's default" and is dropped on the Dart side. */
    private fun loadDeviceReminders(): Map<Long, List<Int>> {
        val byEvent = HashMap<Long, MutableList<Int>>()
        contentResolver.query(
            Reminders.CONTENT_URI,
            arrayOf(Reminders.EVENT_ID, Reminders.MINUTES),
            "${Reminders.METHOD} IN (${Reminders.METHOD_DEFAULT}, ${Reminders.METHOD_ALERT})",
            null,
            null,
        )?.use { c ->
            while (c.moveToNext()) {
                byEvent.getOrPut(c.getLong(0)) { ArrayList() }.add(c.getInt(1))
            }
        }
        return byEvent
    }

    private fun queueKairosIntent(intent: Intent?) {
        val action = intent?.action ?: return
        val extra = when (action) {
            KAIROS_ACTION -> KAIROS_PAYLOAD_EXTRA
            LEGACY_KAIROS_ACTION -> LEGACY_KAIROS_PAYLOAD_EXTRA
            else -> return
        }
        val payload = intent.getStringExtra(extra) ?: return
        if (payload.toByteArray(Charsets.UTF_8).size > MAX_KAIROS_PAYLOAD_BYTES) return
        pendingKairosTask = payload
        deliverPendingKairosTask()
    }

    private fun deliverPendingKairosTask() {
        val payload = pendingKairosTask ?: return
        if (!kairosDartReady) return
        pendingKairosTask = null
        kairosChannel?.invokeMethod("kairosTask", payload)
    }

    private fun openPlace(call: MethodCall, result: Result) {
        if (call.method != "open") {
            result.notImplemented()
            return
        }
        val uri = geoUri(call.argument<String>("uri"))
        if (uri == null) {
            result.error("invalid_geo", "Refusing to open this URI", null)
            return
        }
        val roadstr = roadstrInstalled()
        val targeted = Intent(Intent.ACTION_VIEW, uri).apply {
            if (roadstr) setPackage(ROADSTR_PACKAGE)
        }
        if (startGeo(targeted)) {
            result.success(if (roadstr) "roadstr" else "geo")
            return
        }
        if (roadstr && startGeo(Intent(Intent.ACTION_VIEW, uri))) {
            result.success("geo")
            return
        }
        result.success("unavailable")
    }

    private fun geoUri(raw: String?): Uri? {
        if (raw == null || raw.length > 2000 || raw.any { it == '\n' || it == '\r' }) {
            return null
        }
        val uri = Uri.parse(raw)
        if (uri.scheme != "geo" || !geoCoordinatesOk(uri)) return null
        return uri
    }

    private fun geoCoordinatesOk(uri: Uri): Boolean {
        val query = uri.getQueryParameter("q") ?: return false
        val head = query.substringBefore('(').trim()
        val parts = head.split(',')
        if (parts.size != 2) return false
        val lat = parts[0].trim().toDoubleOrNull() ?: return false
        val lon = parts[1].trim().toDoubleOrNull() ?: return false
        if (!lat.isFinite() || !lon.isFinite()) return false
        return lat in -90.0..90.0 && lon in -180.0..180.0
    }

    private fun roadstrInstalled(): Boolean {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                packageManager.getPackageInfo(
                    ROADSTR_PACKAGE,
                    PackageManager.PackageInfoFlags.of(0),
                )
            } else {
                @Suppress("DEPRECATION")
                packageManager.getPackageInfo(ROADSTR_PACKAGE, 0)
            }
            true
        } catch (_: PackageManager.NameNotFoundException) {
            false
        }
    }

    private fun startGeo(intent: Intent): Boolean {
        return try {
            startActivity(intent)
            true
        } catch (_: ActivityNotFoundException) {
            false
        }
    }

    private fun copySensitive(value: String) {
        val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val clip = ClipData.newPlainText("Echoes Calendar private key", value)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            clip.description.extras = PersistableBundle().apply {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    putBoolean(android.content.ClipDescription.EXTRA_IS_SENSITIVE, true)
                } else {
                    putBoolean(SENSITIVE_CLIPBOARD_FLAG, true)
                }
            }
        }
        clipboard.setPrimaryClip(clip)

        // Limit how long a private key remains available to other foreground
        // apps on Android versions that don't clear sensitive clips quickly.
        Handler(Looper.getMainLooper()).postDelayed({
            val current = clipboard.primaryClip?.getItemAt(0)?.coerceToText(this)?.toString()
            if (current == value) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) clipboard.clearPrimaryClip()
                else clipboard.setPrimaryClip(ClipData.newPlainText("", ""))
            }
        }, 60_000L)
    }
}
