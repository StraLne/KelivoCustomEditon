package com.psyche.kelivo

import android.Manifest
import android.app.Activity
import android.app.AppOpsManager
import android.app.usage.UsageEvents
import android.app.usage.UsageStatsManager
import android.content.ActivityNotFoundException
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.database.Cursor
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.provider.AlarmClock
import android.provider.CalendarContract
import android.provider.Settings
import android.provider.Telephony
import android.telephony.SmsManager
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.time.Instant
import java.time.LocalDate
import java.time.LocalDateTime
import java.time.OffsetDateTime
import java.time.ZoneId
import java.io.File
import java.time.ZoneOffset
import java.time.ZonedDateTime
import java.util.concurrent.Executors

/**
 * Native backend for the AI assistant's device-local tools:
 * screen time (usage stats), calendar query/creation and one-shot location.
 *
 * All methods receive the tool arguments as a JSON string and return a JSON
 * string payload. Errors that the LLM should see (missing permission, bad
 * arguments) are returned as JSON payloads with an "error" field instead of
 * platform errors, so the model can relay them to the user.
 */
class DeviceLocalToolsHandler(private val context: Context) {
    private var attachedActivity: Activity? = context as? Activity
    private val activity: Activity get() = requireNotNull(attachedActivity) { "foreground_activity_required" }

    fun attachActivity(activity: Activity) { attachedActivity = activity }
    fun detachActivity(activity: Activity) {
        if (attachedActivity !== activity) return
        attachedActivity = null
        pendingCalendarPermissionCallback?.invoke(false)
        pendingCalendarPermissionCallback = null
        pendingLocationPermissionCallback?.invoke(false, false)
        pendingLocationPermissionCallback = null
        pendingSmsPermissionCallback?.invoke(false)
        pendingSmsPermissionCallback = null
    }

    companion object {
        const val CHANNEL_NAME = "app.device_tools"
        const val CALENDAR_PERMISSION_REQUEST_CODE = 4201
        const val LOCATION_PERMISSION_REQUEST_CODE = 4202
        const val SMS_PERMISSION_REQUEST_CODE = 4203
    }

    private val executor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())
    private var pendingCalendarPermissionCallback: ((Boolean) -> Unit)? = null
    private var pendingLocationPermissionCallback: ((Boolean, Boolean) -> Unit)? = null
    private var pendingSmsPermissionCallback: ((Boolean) -> Unit)? = null
    private val locationHandler = LocationToolHandler(context)

    fun configure(messenger: BinaryMessenger) {
        val channel = MethodChannel(messenger, CHANNEL_NAME)
        channel.setMethodCallHandler { call, result ->
            val argsJson = call.arguments as? String ?: "{}"
            when (call.method) {
                "phoneControlStatus" -> result.success(PhoneControlService.status(context))
                "phoneControl" -> PhoneControlService.execute(argsJson) { result.success(it) }
                "openAccessibilitySettings" -> {
                    try {
                        activity.startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                        result.success(null)
                    } catch (e: Exception) {
                        result.error("SETTINGS_UNAVAILABLE", e.message, null)
                    }
                }
                "hasUsageStatsPermission" -> result.success(hasUsageStatsPermission())
                "openUsageAccessSettings" -> {
                    openUsageAccessSettings()
                    result.success(null)
                }
                "hasCalendarPermission" -> result.success(hasCalendarPermission())
                "requestCalendarPermission" -> requestCalendarPermission(result)
                "hasLocationPermission" -> result.success(locationHandler.hasPermission())
                "requestLocationPermission" -> requestLocationPermission { granted, permanentlyDenied ->
                    if (permanentlyDenied) {
                        result.error(
                            "LOCATION_PERMISSION_PERMANENTLY_DENIED",
                            "Allow location permission in system Settings.",
                            null,
                        )
                    } else {
                        result.success(granted)
                    }
                }
                "openAppSettings" -> {
                    try {
                        activity.startActivity(
                            Intent(
                                Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                                Uri.fromParts("package", context.packageName, null),
                            ),
                        )
                        result.success(null)
                    } catch (e: Exception) {
                        result.error("SETTINGS_UNAVAILABLE", e.message, null)
                    }
                }
                "getCurrentLocation" -> {
                    if (locationHandler.hasPermission()) {
                        locationHandler.getCurrentLocation(result)
                    } else {
                        requestLocationPermission { granted, _ ->
                            if (granted) {
                                locationHandler.getCurrentLocation(result)
                            } else {
                                result.success(
                                    errorPayload(
                                        "NO_PERMISSION",
                                        "Location permission is not granted. Please allow location " +
                                            "while using the app in system Settings and try again.",
                                    ),
                                )
                            }
                        }
                    }
                }
                "getScreenTime" -> handleScreenTime(argsJson, result)
                "queryCalendar" -> withCalendarPermission(
                    arrayOf(Manifest.permission.READ_CALENDAR),
                    result,
                ) { runAsync(result) { queryCalendar(JSONObject(argsJson)) } }
                "createCalendarEvent" -> withCalendarPermission(
                    arrayOf(Manifest.permission.READ_CALENDAR, Manifest.permission.WRITE_CALENDAR),
                    result,
                ) { runAsync(result) { createCalendarEvent(JSONObject(argsJson)) } }
                "modifyCalendarEvent" -> withCalendarPermission(
                    arrayOf(Manifest.permission.READ_CALENDAR, Manifest.permission.WRITE_CALENDAR),
                    result,
                ) { runAsync(result) { modifyCalendarEvent(JSONObject(argsJson)) } }
                "setAlarm" -> handleSetAlarm(argsJson, result)
                "hasSmsPermission" -> result.success(hasSmsPermission())
                "requestSmsPermission" -> requestSmsPermission(result)
                "hasFileAccess" -> result.success(hasFileAccess())
                "openFileAccessSettings" -> {
                    openFileAccessSettings()
                    result.success(null)
                }
                "smsTool" -> handleSmsTool(argsJson, result)
                "filesTool" -> handleFilesTool(argsJson, result)
                "installedAppsTool" -> handleInstalledAppsTool(argsJson, result)
                else -> result.notImplemented()
            }
        }
    }

    /** Forwarded from the Activity. Returns true when the request was ours. */
    fun onRequestPermissionsResult(
        requestCode: Int,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode == LOCATION_PERMISSION_REQUEST_CODE) {
            val callback = pendingLocationPermissionCallback
            pendingLocationPermissionCallback = null
            // Approximate (coarse) permission alone is sufficient.
            val granted = locationHandler.hasPermission()
            // Check after a completed request: false before the first request
            // does not mean permanent denial. Empty results indicate cancellation.
            val permanentlyDenied = attachedActivity != null && !granted && grantResults.isNotEmpty() &&
                !ActivityCompat.shouldShowRequestPermissionRationale(activity, Manifest.permission.ACCESS_COARSE_LOCATION) &&
                !ActivityCompat.shouldShowRequestPermissionRationale(activity, Manifest.permission.ACCESS_FINE_LOCATION)
            callback?.invoke(granted, permanentlyDenied)
            return true
        }
        if (requestCode == SMS_PERMISSION_REQUEST_CODE) {
            val callback = pendingSmsPermissionCallback
            pendingSmsPermissionCallback = null
            val granted = grantResults.isNotEmpty() &&
                grantResults.all { it == PackageManager.PERMISSION_GRANTED }
            callback?.invoke(granted)
            return true
        }
        if (requestCode != CALENDAR_PERMISSION_REQUEST_CODE) return false
        val callback = pendingCalendarPermissionCallback ?: return true
        pendingCalendarPermissionCallback = null
        val granted = grantResults.isNotEmpty() && grantResults.all { it == PackageManager.PERMISSION_GRANTED }
        callback(granted)
        return true
    }

    fun dispose() {
        locationHandler.dispose()
        pendingLocationPermissionCallback?.invoke(false, false)
        pendingLocationPermissionCallback = null
        pendingSmsPermissionCallback?.invoke(false)
        pendingSmsPermissionCallback = null
    }

    // ---------------------------------------------------------------------
    // Permission helpers
    // ---------------------------------------------------------------------

    private fun requestLocationPermission(completion: (Boolean, Boolean) -> Unit) {
        if (locationHandler.hasPermission()) {
            completion(true, false)
            return
        }
        if (pendingCalendarPermissionCallback != null || pendingLocationPermissionCallback != null) {
            completion(false, false)
            return
        }
        if (attachedActivity == null) {
            completion(false, false)
            return
        }
        pendingLocationPermissionCallback = completion
        ActivityCompat.requestPermissions(
            activity,
            arrayOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION),
            LOCATION_PERMISSION_REQUEST_CODE,
        )
    }

    private fun calendarPermissions(): Array<String> = arrayOf(
        Manifest.permission.READ_CALENDAR,
        Manifest.permission.WRITE_CALENDAR,
    )

    private fun hasCalendarPermission(): Boolean {
        return calendarPermissions().all {
            ContextCompat.checkSelfPermission(context, it) == PackageManager.PERMISSION_GRANTED
        }
    }

    /** Used by the assistant settings toggle — returns a boolean grant result. */
    private fun requestCalendarPermission(result: MethodChannel.Result) {
        val missing = calendarPermissions().filter {
            ContextCompat.checkSelfPermission(context, it) != PackageManager.PERMISSION_GRANTED
        }
        if (missing.isEmpty()) {
            result.success(true)
            return
        }
        if (pendingCalendarPermissionCallback != null || pendingLocationPermissionCallback != null) {
            result.success(false)
            return
        }
        if (attachedActivity == null) {
            result.success(false)
            return
        }
        pendingCalendarPermissionCallback = { granted -> result.success(granted) }
        ActivityCompat.requestPermissions(
            activity,
            missing.toTypedArray(),
            CALENDAR_PERMISSION_REQUEST_CODE,
        )
    }

    private fun withCalendarPermission(
        permissions: Array<String>,
        result: MethodChannel.Result,
        action: () -> Unit,
    ) {
        val missing = permissions.filter {
            ContextCompat.checkSelfPermission(context, it) != PackageManager.PERMISSION_GRANTED
        }
        if (missing.isEmpty()) {
            action()
            return
        }
        if (pendingCalendarPermissionCallback != null || pendingLocationPermissionCallback != null) {
            result.success(
                errorPayload(
                    "PERMISSION_REQUEST_IN_PROGRESS",
                    "Another permission request is already in progress. Please try again.",
                ),
            )
            return
        }
        if (attachedActivity == null) {
            result.success(errorPayload("FOREGROUND_REQUIRED", "Open Kelivo to grant calendar permission."))
            return
        }
        pendingCalendarPermissionCallback = { granted ->
            if (granted) {
                action()
            } else {
                result.success(
                    errorPayload(
                        "NO_PERMISSION",
                        "Calendar permission is not granted. Please ask the user to grant the " +
                            "calendar permission to this app and try again.",
                    ),
                )
            }
        }
        ActivityCompat.requestPermissions(activity, missing.toTypedArray(), CALENDAR_PERMISSION_REQUEST_CODE)
    }

    private fun hasUsageStatsPermission(): Boolean {
        val appOps = context.getSystemService(Context.APP_OPS_SERVICE) as AppOpsManager
        val mode = if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.Q) {
            appOps.unsafeCheckOpNoThrow(
                AppOpsManager.OPSTR_GET_USAGE_STATS,
                Process.myUid(),
                context.packageName,
            )
        } else {
            @Suppress("DEPRECATION")
            appOps.checkOpNoThrow(
                AppOpsManager.OPSTR_GET_USAGE_STATS,
                Process.myUid(),
                context.packageName,
            )
        }
        return mode == AppOpsManager.MODE_ALLOWED
    }

    private fun openUsageAccessSettings() {
        try {
            activity.startActivity(
                Intent(
                    Settings.ACTION_USAGE_ACCESS_SETTINGS,
                    Uri.fromParts("package", context.packageName, null),
                ),
            )
        } catch (_: Exception) {
            try {
                activity.startActivity(Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS))
            } catch (_: Exception) {
                // Settings page unavailable; the error payload still informs the model.
            }
        }
    }

    // ---------------------------------------------------------------------
    // Async plumbing
    // ---------------------------------------------------------------------

    private fun runAsync(result: MethodChannel.Result, block: () -> String) {
        executor.execute {
            val payload = try {
                block()
            } catch (e: Exception) {
                errorPayload("EXECUTION_ERROR", e.message ?: "Tool execution failed.")
            }
            mainHandler.post { result.success(payload) }
        }
    }

    private fun errorPayload(error: String, message: String): String {
        return JSONObject().put("error", error).put("message", message).toString()
    }

    // ---------------------------------------------------------------------
    // Screen time
    // ---------------------------------------------------------------------

    private fun handleScreenTime(argsJson: String, result: MethodChannel.Result) {
        if (!hasUsageStatsPermission()) {
            openUsageAccessSettings()
            result.success(
                errorPayload(
                    "NO_PERMISSION",
                    "Usage access permission is not granted. The system settings page has been " +
                        "opened; please ask the user to enable 'Usage access' for this app and try again.",
                ),
            )
            return
        }
        runAsync(result) { computeScreenTime(JSONObject(argsJson)) }
    }

    private fun computeScreenTime(params: JSONObject): String {
        val top = params.optString("top").toIntOrNull()?.coerceIn(1, 50)
            ?: params.optInt("top", 10).coerceIn(1, 50)

        val now = ZonedDateTime.now()
        val zone = now.zone
        val beginRaw = params.optString("begin").takeIf { it.isNotBlank() }
        val endRaw = params.optString("end").takeIf { it.isNotBlank() }
        val rangePreset = params.optString("range").takeIf { it.isNotBlank() } ?: "today"

        val startTime: ZonedDateTime
        val endTime: ZonedDateTime
        try {
            endTime = endRaw?.let { parseTime(it, zone) } ?: now
            startTime = if (beginRaw != null) {
                parseTime(beginRaw, zone)
            } else when (rangePreset) {
                "week" -> now.minusDays(7)
                else -> now.toLocalDate().atStartOfDay(zone)
            }
        } catch (e: Exception) {
            return errorPayload("INVALID_TIME", e.message ?: "Invalid time format for begin/end.")
        }
        if (!startTime.isBefore(endTime)) {
            return errorPayload("INVALID_RANGE", "begin must be earlier than end.")
        }

        val isCustom = beginRaw != null || endRaw != null
        val startMs = startTime.toInstant().toEpochMilli()
        val endMs = endTime.toInstant().toEpochMilli()

        val usageStatsManager =
            context.getSystemService(Context.USAGE_STATS_SERVICE) as UsageStatsManager
        val pm = context.packageManager

        val launcherPackages = resolveLauncherPackages(pm)
        val foregroundMs = computeForegroundTime(usageStatsManager, startMs, endMs, launcherPackages)

        val sorted = foregroundMs.entries
            .filter { it.value > 0 }
            .sortedByDescending { it.value }
        val totalMs = sorted.sumOf { it.value }

        val apps = JSONArray()
        sorted.take(top).forEach { entry ->
            apps.put(
                JSONObject()
                    .put("package", entry.key)
                    .put("app_name", resolveAppName(pm, entry.key))
                    .put("total_ms", entry.value)
                    .put("total_minutes", entry.value / 60000),
            )
        }

        return JSONObject()
            .put("range", if (isCustom) "custom" else rangePreset)
            .put("start", startTime.withNano(0).toString())
            .put("end", endTime.withNano(0).toString())
            .put("total_ms", totalMs)
            .put("total_minutes", totalMs / 60000)
            .put("apps", apps)
            .toString()
    }

    // 计算屏幕时间时向前回看的窗口(12h), 用于还原区间开始时刻已在前台的 App.
    private val lookbackMs = 12L * 60 * 60 * 1000

    /**
     * 用"全局单一前台"模型计算 [startMs, endMs) 区间内每个 App 的前台时长(毫秒).
     * 任意时刻只有一个 App 计时: 新 App 进前台先结算上一个, 息屏停止计时;
     * 区间起点向前回看以补回"开始前已在前台"的使用段, 结算时裁剪回区间内.
     */
    @Suppress("DEPRECATION")
    private fun computeForegroundTime(
        usageStatsManager: UsageStatsManager,
        startMs: Long,
        endMs: Long,
        excludedPackages: Set<String>,
    ): Map<String, Long> {
        val foregroundMs = HashMap<String, Long>()
        val events = usageStatsManager.queryEvents(startMs - lookbackMs, endMs)
        val event = UsageEvents.Event()

        var currentPkg: String? = null
        var currentStart = 0L

        fun settle(until: Long) {
            val pkg = currentPkg
            currentPkg = null
            if (pkg == null || pkg in excludedPackages) return
            val from = maxOf(currentStart, startMs)
            val duration = until - from
            if (duration > 0) {
                foregroundMs[pkg] = (foregroundMs[pkg] ?: 0L) + duration
            }
        }

        while (events.hasNextEvent()) {
            events.getNextEvent(event)
            when (event.eventType) {
                UsageEvents.Event.MOVE_TO_FOREGROUND -> {
                    if (event.packageName != currentPkg) {
                        settle(event.timeStamp)
                        currentPkg = event.packageName
                        currentStart = event.timeStamp
                    }
                }

                UsageEvents.Event.MOVE_TO_BACKGROUND -> {
                    if (event.packageName == currentPkg) {
                        settle(event.timeStamp)
                    }
                }

                UsageEvents.Event.SCREEN_NON_INTERACTIVE -> {
                    settle(event.timeStamp)
                }
            }
        }
        settle(endMs)
        return foregroundMs
    }

    private fun resolveLauncherPackages(pm: PackageManager): Set<String> {
        val intent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME)
        return runCatching {
            pm.queryIntentActivities(intent, 0)
                .mapNotNull { it.activityInfo?.packageName }
                .toSet()
        }.getOrDefault(emptySet())
    }

    private fun resolveAppName(pm: PackageManager, packageName: String): String {
        return runCatching {
            pm.getApplicationLabel(pm.getApplicationInfo(packageName, 0)).toString()
        }.getOrDefault(packageName)
    }

    // ---------------------------------------------------------------------
    // Calendar query
    // ---------------------------------------------------------------------

    private fun queryCalendar(params: JSONObject): String {
        val limit = params.optString("limit").toIntOrNull()?.coerceIn(1, 100)
            ?: params.optInt("limit", 20).coerceIn(1, 100)
        val query = params.optString("query").takeIf { it.isNotBlank() }

        val now = ZonedDateTime.now()
        val zone = now.zone
        val beginRaw = params.optString("begin").takeIf { it.isNotBlank() }
        val endRaw = params.optString("end").takeIf { it.isNotBlank() }
        val rangePreset = params.optString("range").takeIf { it.isNotBlank() } ?: "today"

        val startTime: ZonedDateTime
        val endTime: ZonedDateTime
        try {
            startTime = if (beginRaw != null) {
                parseTime(beginRaw, zone)
            } else when (rangePreset) {
                "week" -> now.toLocalDate().atStartOfDay(zone).minusDays(now.dayOfWeek.value.toLong() - 1)
                "month" -> now.toLocalDate().withDayOfMonth(1).atStartOfDay(zone)
                else -> now.toLocalDate().atStartOfDay(zone)
            }
            endTime = if (endRaw != null) {
                parseTime(endRaw, zone)
            } else if (beginRaw != null) {
                // Custom interval: 'range' is ignored per the tool contract, and
                // the end defaults to now (matches iOS).
                now
            } else when (rangePreset) {
                "week" -> startTime.plusDays(7)
                "month" -> startTime.plusMonths(1)
                else -> now.toLocalDate().plusDays(1).atStartOfDay(zone)
            }
        } catch (e: Exception) {
            return errorPayload("INVALID_TIME", e.message ?: "Invalid time format for begin/end.")
        }
        if (!startTime.isBefore(endTime)) {
            return errorPayload("INVALID_RANGE", "begin must be earlier than end.")
        }

        val startMs = startTime.toInstant().toEpochMilli()
        val endMs = endTime.toInstant().toEpochMilli()

        val projection = arrayOf(
            CalendarContract.Instances.EVENT_ID,
            CalendarContract.Instances.TITLE,
            CalendarContract.Instances.DESCRIPTION,
            CalendarContract.Instances.EVENT_LOCATION,
            CalendarContract.Instances.BEGIN,
            CalendarContract.Instances.END,
            CalendarContract.Instances.ALL_DAY,
            CalendarContract.Instances.CALENDAR_DISPLAY_NAME,
        )
        // Escape LIKE wildcards so the keyword is matched literally as a
        // substring (e.g. searching "100%" must not act as a wildcard).
        val selection = if (query != null) "${CalendarContract.Instances.TITLE} LIKE ? ESCAPE '\\'" else null
        val selectionArgs = if (query != null) {
            val escaped = query
                .replace("\\", "\\\\")
                .replace("%", "\\%")
                .replace("_", "\\_")
            arrayOf("%$escaped%")
        } else null

        val uri = CalendarContract.Instances.CONTENT_URI.buildUpon()
            .appendPath(startMs.toString())
            .appendPath(endMs.toString())
            .build()

        val events = JSONArray()
        context.contentResolver.query(
            uri,
            projection,
            selection,
            selectionArgs,
            "${CalendarContract.Instances.BEGIN} ASC",
        )?.use { cursor ->
            var count = 0
            while (cursor.moveToNext() && count < limit) {
                val dtStart = cursor.getLong(4)
                val dtEnd = cursor.getLong(5)
                val allDay = cursor.getInt(6) == 1
                val obj = JSONObject()
                    // Keep ids as strings so they round-trip through the
                    // model's JSON schema without losing precision.
                    .put("id", cursor.getLong(0).toString())
                    .put("title", cursor.getString(1) ?: "")
                    .put("description", cursor.getString(2) ?: "")
                    .put("location", cursor.getString(3) ?: "")
                if (allDay) {
                    obj.put("start", Instant.ofEpochMilli(dtStart).atZone(ZoneOffset.UTC).toLocalDate().toString())
                    obj.put(
                        "end",
                        if (dtEnd > 0) Instant.ofEpochMilli(dtEnd).atZone(ZoneOffset.UTC).toLocalDate().toString() else "",
                    )
                } else {
                    obj.put("start", Instant.ofEpochMilli(dtStart).atZone(zone).withNano(0).toString())
                    obj.put(
                        "end",
                        if (dtEnd > 0) Instant.ofEpochMilli(dtEnd).atZone(zone).withNano(0).toString() else "",
                    )
                }
                obj.put("all_day", allDay)
                obj.put("calendar", cursor.getString(7) ?: "")
                events.put(obj)
                count++
            }
        }

        return JSONObject()
            .put("range_start", startTime.withNano(0).toString())
            .put("range_end", endTime.withNano(0).toString())
            .put("count", events.length())
            .put("events", events)
            .toString()
    }

    // ---------------------------------------------------------------------
    // Calendar create
    // ---------------------------------------------------------------------

    private fun createCalendarEvent(params: JSONObject): String {
        val title = params.optString("title").takeIf { it.isNotBlank() }
        val startRaw = params.optString("start").takeIf { it.isNotBlank() }
        val endRaw = params.optString("end").takeIf { it.isNotBlank() }
        val allDay = params.optBoolean("all_day", false)

        if (title == null || startRaw == null) {
            return errorPayload("MISSING_REQUIRED", "Both 'title' and 'start' are required.")
        }

        val zone = ZoneId.systemDefault()
        val startTime: ZonedDateTime
        val endTime: ZonedDateTime
        try {
            startTime = parseTime(startRaw, zone)
            endTime = if (endRaw != null) {
                parseTime(endRaw, zone)
            } else if (allDay) {
                startTime.toLocalDate().plusDays(1).atStartOfDay(zone)
            } else {
                startTime.plusHours(1)
            }
        } catch (e: Exception) {
            return errorPayload("INVALID_TIME", e.message ?: "Invalid time format.")
        }
        if (!startTime.isBefore(endTime)) {
            return errorPayload("INVALID_RANGE", "end must be later than start.")
        }

        val description = params.optString("description")
        val location = params.optString("location")
        val reminderMinutes = parseReminderMinutes(params.opt("reminders"))

        val eventStartMillis: Long
        val eventEndMillis: Long
        val eventTimeZone: String
        if (allDay) {
            val startDate = startTime.toLocalDate()
            val endDate = endTime.toLocalDate()
            if (!startDate.isBefore(endDate)) {
                return errorPayload("INVALID_RANGE", "all-day event end date must be later than start date.")
            }
            eventStartMillis = startDate.atStartOfDay(ZoneOffset.UTC).toInstant().toEpochMilli()
            eventEndMillis = endDate.atStartOfDay(ZoneOffset.UTC).toInstant().toEpochMilli()
            eventTimeZone = "UTC"
        } else {
            eventStartMillis = startTime.toInstant().toEpochMilli()
            eventEndMillis = endTime.toInstant().toEpochMilli()
            eventTimeZone = zone.id
        }

        val calendarId = getDefaultCalendarId()
            ?: return errorPayload(
                "NO_CALENDAR",
                "No calendar account found on this device. Please add a calendar account first.",
            )

        val values = ContentValues().apply {
            put(CalendarContract.Events.CALENDAR_ID, calendarId)
            put(CalendarContract.Events.TITLE, title)
            put(CalendarContract.Events.DESCRIPTION, description)
            put(CalendarContract.Events.EVENT_LOCATION, location)
            put(CalendarContract.Events.DTSTART, eventStartMillis)
            put(CalendarContract.Events.DTEND, eventEndMillis)
            put(CalendarContract.Events.EVENT_TIMEZONE, eventTimeZone)
            if (allDay) {
                put(CalendarContract.Events.ALL_DAY, 1)
            }
        }

        val uri = context.contentResolver.insert(CalendarContract.Events.CONTENT_URI, values)
            ?: return errorPayload("INSERT_FAILED", "Failed to insert calendar event.")

        val eventId = ContentUris.parseId(uri)
        val savedReminders = insertReminders(eventId, reminderMinutes)
        if (savedReminders.isNotEmpty()) {
            // 只有提醒真的写进去了才置 HAS_ALARM, 否则事件行会谎称有闹钟.
            runCatching {
                context.contentResolver.update(
                    ContentUris.withAppendedId(CalendarContract.Events.CONTENT_URI, eventId),
                    ContentValues().apply { put(CalendarContract.Events.HAS_ALARM, 1) },
                    null,
                    null,
                )
            }
        }

        val payload = JSONObject()
            .put("success", true)
            .put("event_id", eventId)
            .put("title", title)
            .put("start", startTime.withNano(0).toString())
            .put("end", endTime.withNano(0).toString())
            .put("all_day", allDay)
            .put("location", location)
            .put("reminders", JSONArray(savedReminders))
        if (savedReminders.size < reminderMinutes.size) {
            // 事件已经建好了, 但部分/全部提醒被日历账户拒绝; 必须让模型看见,
            // 否则它会告诉用户提醒已设置.
            payload
                .put("reminders_requested", JSONArray(reminderMinutes))
                .put(
                    "warning",
                    "The event was created, but the calendar account rejected some reminders. " +
                        "Tell the user which reminders were actually saved.",
                )
        }
        return payload.toString()
    }

    // ---------------------------------------------------------------------
    // Calendar modify / delete
    // ---------------------------------------------------------------------

    private class ToolError(val code: String, override val message: String) : Exception(message)

    private data class CalendarAccount(
        val accountType: String?,
        val accountName: String?,
        val accessLevel: Int?,
    ) {
        val isLocal: Boolean
            get() {
                // AOSP local calendars use ACCOUNT_TYPE_LOCAL ("LOCAL"). Some
                // OEM calendar apps register their own on-device account type
                // with "local" in it, while Google/Exchange accounts never do.
                val type = accountType?.trim()?.lowercase().orEmpty()
                val name = accountName?.trim()?.lowercase().orEmpty()
                return type == CalendarContract.ACCOUNT_TYPE_LOCAL.lowercase() ||
                    type.contains("local") ||
                    name == "local"
            }
    }

    private data class CalendarEventRow(
        val id: Long,
        val calendarId: Long,
        val title: String?,
        val description: String?,
        val location: String?,
        val dtStart: Long,
        val dtEnd: Long,
        val duration: String?,
        val allDay: Boolean,
        val timeZone: String?,
        val endTimeZone: String?,
        val rrule: String?,
        val rdate: String?,
        val exdate: String?,
        val exrule: String?,
        val status: Int?,
        val availability: Int?,
        val eventColor: Int?,
        val eventColorKey: String?,
        val selfAttendeeStatus: Int?,
        val accessLevel: Int?,
        val hasAlarm: Boolean,
    )

    private data class EventOccurrence(val startMs: Long, val endMs: Long)

    private fun modifyCalendarEvent(params: JSONObject): String {
        return try {
            modifyCalendarEventInner(params)
        } catch (error: ToolError) {
            errorPayload(error.code, error.message)
        }
    }

    private fun modifyCalendarEventInner(params: JSONObject): String {
        val action = params.optString("action").trim().lowercase()
        if (action != "update" && action != "delete") {
            return errorPayload("INVALID_ARGS", "'action' must be 'update' or 'delete'.")
        }
        val eventId = params.optString("id").trim().toLongOrNull()
            ?: return errorPayload(
                "INVALID_ARGS",
                "'id' must be an event id returned by calendar_query.",
            )
        val scope = params.optString("scope").trim().lowercase().ifEmpty {
            if (params.optString("occurrence_start").isNotBlank()) {
                "occurrence"
            } else {
                "series"
            }
        }
        if (scope != "series" && scope != "occurrence") {
            return errorPayload("INVALID_ARGS", "'scope' must be 'series' or 'occurrence'.")
        }

        val row = readEventRow(eventId) ?: return errorPayload(
            "NOT_FOUND",
            "Calendar event $eventId was not found or was deleted.",
        )
        val calendar = readCalendarAccount(row.calendarId) ?: return errorPayload(
            "NOT_FOUND",
            "The calendar that owns event $eventId was not found.",
        )
        if (!calendar.isLocal) {
            return errorPayload(
                "NON_LOCAL_CALENDAR",
                "Only the phone's local calendar is supported. This event belongs to " +
                    "'${calendar.accountName ?: "unknown"}' (${calendar.accountType ?: "unknown"}). " +
                    "Edit it in the system calendar app instead.",
            )
        }
        val requiredAccess = if (action == "delete") {
            CalendarContract.Calendars.CAL_ACCESS_EDITOR
        } else {
            CalendarContract.Calendars.CAL_ACCESS_CONTRIBUTOR
        }
        val accessLevel = calendar.accessLevel
        if (accessLevel != null && accessLevel < requiredAccess) {
            return errorPayload("READ_ONLY", "The local calendar is read-only for this app.")
        }

        val recurring = !row.rrule.isNullOrBlank()
        if (!recurring && !row.rdate.isNullOrBlank()) {
            return errorPayload(
                "UNSUPPORTED_RECURRENCE",
                "This event uses RDATE recurrence, which cannot be split safely. " +
                    "Edit it in the system calendar app instead.",
            )
        }
        if (!row.exrule.isNullOrBlank()) {
            return errorPayload(
                "UNSUPPORTED_RECURRENCE",
                "This event uses EXRULE recurrence, which cannot be split safely. " +
                    "Edit it in the system calendar app instead.",
            )
        }

        if (scope == "series" || !recurring) {
            return if (action == "update") {
                updateSeriesEvent(row, params)
            } else {
                deleteSeriesEvent(row)
            }
        }

        val occurrenceRaw = params.optString("occurrence_start").trim()
        if (occurrenceRaw.isEmpty()) {
            return errorPayload(
                "INVALID_ARGS",
                "'occurrence_start' is required when scope='occurrence'.",
            )
        }
        val occurrence = resolveOccurrence(row, occurrenceRaw) ?: return errorPayload(
            "OCCURRENCE_NOT_FOUND",
            "No occurrence of event $eventId starts at '$occurrenceRaw'. " +
                "Re-run calendar_query and pass the exact 'start' of the occurrence.",
        )
        return splitOccurrenceEvent(row, occurrence, action, params)
    }

    private fun readEventRow(id: Long): CalendarEventRow? {
        val projection = arrayOf(
            CalendarContract.Events._ID,
            CalendarContract.Events.CALENDAR_ID,
            CalendarContract.Events.TITLE,
            CalendarContract.Events.DESCRIPTION,
            CalendarContract.Events.EVENT_LOCATION,
            CalendarContract.Events.DTSTART,
            CalendarContract.Events.DTEND,
            CalendarContract.Events.DURATION,
            CalendarContract.Events.ALL_DAY,
            CalendarContract.Events.EVENT_TIMEZONE,
            CalendarContract.Events.EVENT_END_TIMEZONE,
            CalendarContract.Events.RRULE,
            CalendarContract.Events.RDATE,
            CalendarContract.Events.EXDATE,
            CalendarContract.Events.EXRULE,
            CalendarContract.Events.STATUS,
            CalendarContract.Events.AVAILABILITY,
            CalendarContract.Events.EVENT_COLOR,
            CalendarContract.Events.EVENT_COLOR_KEY,
            CalendarContract.Events.SELF_ATTENDEE_STATUS,
            CalendarContract.Events.ACCESS_LEVEL,
            CalendarContract.Events.HAS_ALARM,
            CalendarContract.Events.DELETED,
        )
        context.contentResolver.query(eventUri(id), projection, null, null, null)?.use { cursor ->
            if (!cursor.moveToFirst()) return null
            if (cursor.getInt(cursor.getColumnIndexOrThrow(CalendarContract.Events.DELETED)) == 1) {
                return null
            }
            return CalendarEventRow(
                id = id,
                calendarId = cursor.getLong(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.CALENDAR_ID),
                ),
                title = cursor.stringOrNull(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.TITLE),
                ),
                description = cursor.stringOrNull(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.DESCRIPTION),
                ),
                location = cursor.stringOrNull(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.EVENT_LOCATION),
                ),
                dtStart = cursor.getLong(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.DTSTART),
                ),
                dtEnd = cursor.getLong(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.DTEND),
                ),
                duration = cursor.stringOrNull(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.DURATION),
                ),
                allDay = cursor.getInt(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.ALL_DAY),
                ) == 1,
                timeZone = cursor.stringOrNull(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.EVENT_TIMEZONE),
                ),
                endTimeZone = cursor.stringOrNull(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.EVENT_END_TIMEZONE),
                ),
                rrule = cursor.stringOrNull(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.RRULE),
                ),
                rdate = cursor.stringOrNull(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.RDATE),
                ),
                exdate = cursor.stringOrNull(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.EXDATE),
                ),
                exrule = cursor.stringOrNull(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.EXRULE),
                ),
                status = cursor.intOrNull(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.STATUS),
                ),
                availability = cursor.intOrNull(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.AVAILABILITY),
                ),
                eventColor = cursor.intOrNull(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.EVENT_COLOR),
                ),
                eventColorKey = cursor.stringOrNull(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.EVENT_COLOR_KEY),
                ),
                selfAttendeeStatus = cursor.intOrNull(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.SELF_ATTENDEE_STATUS),
                ),
                accessLevel = cursor.intOrNull(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.ACCESS_LEVEL),
                ),
                hasAlarm = cursor.getInt(
                    cursor.getColumnIndexOrThrow(CalendarContract.Events.HAS_ALARM),
                ) == 1,
            )
        }
        return null
    }

    private fun readCalendarAccount(calendarId: Long): CalendarAccount? {
        val projection = arrayOf(
            CalendarContract.Calendars.ACCOUNT_TYPE,
            CalendarContract.Calendars.ACCOUNT_NAME,
            CalendarContract.Calendars.CALENDAR_ACCESS_LEVEL,
        )
        val uri = ContentUris.withAppendedId(
            CalendarContract.Calendars.CONTENT_URI,
            calendarId,
        )
        context.contentResolver.query(uri, projection, null, null, null)?.use { cursor ->
            if (!cursor.moveToFirst()) return null
            return CalendarAccount(
                accountType = cursor.stringOrNull(
                    cursor.getColumnIndexOrThrow(CalendarContract.Calendars.ACCOUNT_TYPE),
                ),
                accountName = cursor.stringOrNull(
                    cursor.getColumnIndexOrThrow(CalendarContract.Calendars.ACCOUNT_NAME),
                ),
                accessLevel = cursor.intOrNull(
                    cursor.getColumnIndexOrThrow(CalendarContract.Calendars.CALENDAR_ACCESS_LEVEL),
                ),
            )
        }
        return null
    }

    private fun resolveOccurrence(row: CalendarEventRow, raw: String): EventOccurrence? {
        val zone = eventZone(row)
        val requested = if (row.allDay) {
            parseAllDayInstant(raw)
        } else {
            runCatching { parseTime(raw, zone).toInstant().toEpochMilli() }.getOrNull()
        } ?: return null

        val uri = CalendarContract.Instances.CONTENT_URI.buildUpon()
            .appendPath((requested - 1_000L).toString())
            .appendPath((requested + 1_000L).toString())
            .build()
        val selection = "${CalendarContract.Instances.EVENT_ID} = ?"
        context.contentResolver.query(
            uri,
            arrayOf(CalendarContract.Instances.BEGIN, CalendarContract.Instances.END),
            selection,
            arrayOf(row.id.toString()),
            null,
        )?.use { cursor ->
            while (cursor.moveToNext()) {
                val begin = cursor.getLong(0)
                if (kotlin.math.abs(begin - requested) <= 1_000L) {
                    val end = cursor.getLong(1)
                    return EventOccurrence(
                        begin,
                        if (end > begin) end else begin + eventDurationMs(row),
                    )
                }
            }
        }
        return null
    }

    private fun countOccurrencesBefore(eventId: Long, fromMs: Long, targetMs: Long): Int {
        if (targetMs <= fromMs) return 0
        val uri = CalendarContract.Instances.CONTENT_URI.buildUpon()
            .appendPath(fromMs.toString())
            .appendPath(targetMs.toString())
            .build()
        val selection = "${CalendarContract.Instances.EVENT_ID} = ?"
        context.contentResolver.query(
            uri,
            arrayOf(CalendarContract.Instances.BEGIN),
            selection,
            arrayOf(eventId.toString()),
            null,
        )?.use { cursor ->
            return cursor.count
        }
        return 0
    }

    /**
 * Counts modified/cancelled occurrences of a recurring event before
 * [targetMs]. Android stores them as separate event rows with ORIGINAL_ID set;
 * they are not returned by the Instances query for the series, but the RRULE's
 * COUNT still includes them.
 */
private fun countExceptionsBefore(seriesId: Long, targetMs: Long): Int {
    val projection = arrayOf(
        CalendarContract.Events.ORIGINAL_INSTANCE_TIME,
        CalendarContract.Events.DELETED,
    )
    var count = 0
    context.contentResolver.query(
        CalendarContract.Events.CONTENT_URI,
        projection,
        "${CalendarContract.Events.ORIGINAL_ID} = ?",
        arrayOf(seriesId.toString()),
        null,
    )?.use { cursor ->
        while (cursor.moveToNext()) {
            if (cursor.getInt(1) == 1) continue
            val original = cursor.getLong(0)
            if (original > 0 && original < targetMs) count++
        }
    }
    return count
}

private fun countExceptionsAfter(seriesId: Long, targetMs: Long): Int {
    val projection = arrayOf(
        CalendarContract.Events.ORIGINAL_INSTANCE_TIME,
        CalendarContract.Events.DELETED,
    )
    var count = 0
    context.contentResolver.query(
        CalendarContract.Events.CONTENT_URI,
        projection,
        "${CalendarContract.Events.ORIGINAL_ID} = ?",
        arrayOf(seriesId.toString()),
        null,
    )?.use { cursor ->
        while (cursor.moveToNext()) {
            if (cursor.getInt(1) == 1) continue
            val original = cursor.getLong(0)
            if (original >= targetMs) count++
        }
    }
    return count
}

private fun nextOccurrenceAfter(eventId: Long, afterMs: Long): Long? {
        val start = afterMs + 1L
        val windows = longArrayOf(366L, 366L * 5, 366L * 20, 366L * 100)
        for (days in windows) {
            val end = afterMs + days * 86_400_000L
            if (end <= start) continue
            val uri = CalendarContract.Instances.CONTENT_URI.buildUpon()
                .appendPath(start.toString())
                .appendPath(end.toString())
                .build()
            val selection = "${CalendarContract.Instances.EVENT_ID} = ?"
            context.contentResolver.query(
                uri,
                arrayOf(CalendarContract.Instances.BEGIN),
                selection,
                arrayOf(eventId.toString()),
                "${CalendarContract.Instances.BEGIN} ASC",
            )?.use { cursor ->
                if (cursor.moveToFirst()) return cursor.getLong(0)
            }
        }
        return null
    }

    private fun updateSeriesEvent(row: CalendarEventRow, params: JSONObject): String {
        val fields = listOf("title", "description", "location", "start", "end", "all_day")
        if (fields.none { params.has(it) }) {
            return errorPayload("INVALID_ARGS", "Provide at least one field to update.")
        }
        val zone = eventZone(row)
        val allDay = if (params.has("all_day")) params.optBoolean("all_day") else row.allDay
        // An all-day event is stored in UTC; switching it to timed interprets
        // floating date-times in the device zone instead.
        val parseZone = if (!allDay && row.allDay) ZoneId.systemDefault() else zone
        val startRaw = params.optString("start").takeIf { it.isNotBlank() }
        val endRaw = params.optString("end").takeIf { it.isNotBlank() }
        if (params.has("all_day") && allDay != row.allDay &&
            startRaw == null && endRaw == null
        ) {
            return errorPayload(
                "INVALID_ARGS",
                "Provide 'start' and 'end' when changing 'all_day'.",
            )
        }
        val durationMs = eventDurationMs(row)
        val startMs = when {
            startRaw == null -> row.dtStart
            allDay -> parseAllDayInstant(startRaw!!)
            else -> runCatching { parseTime(startRaw!!, parseZone).toInstant().toEpochMilli() }
                .getOrNull()
        } ?: return errorPayload("INVALID_TIME", "Invalid start time or date.")
        val endMs = when {
            endRaw == null && startRaw == null ->
                if (row.dtEnd > row.dtStart) row.dtEnd else row.dtStart + durationMs
            endRaw == null -> startMs + (if (allDay) maxOf(86_400_000L, durationMs) else durationMs)
            allDay -> parseAllDayInstant(endRaw!!)
            else -> runCatching { parseTime(endRaw!!, parseZone).toInstant().toEpochMilli() }
                .getOrNull()
        } ?: return errorPayload("INVALID_TIME", "Invalid end time or date.")
        if (endMs <= startMs) {
            return errorPayload("INVALID_RANGE", "end must be later than start.")
        }

        val values = ContentValues()
        if (params.has("title")) {
            values.put(CalendarContract.Events.TITLE, params.optString("title"))
        }
        if (params.has("description")) {
            values.put(CalendarContract.Events.DESCRIPTION, params.optString("description"))
        }
        if (params.has("location")) {
            values.put(CalendarContract.Events.EVENT_LOCATION, params.optString("location"))
        }
        if (params.has("start") || params.has("end") || params.has("all_day")) {
            values.put(CalendarContract.Events.DTSTART, startMs)
            values.put(CalendarContract.Events.ALL_DAY, if (allDay) 1 else 0)
            values.put(
                CalendarContract.Events.EVENT_TIMEZONE,
                if (allDay) "UTC" else parseZone.id,
            )
            if (!row.rrule.isNullOrBlank()) {
                values.put(
                    CalendarContract.Events.DURATION,
                    CalendarRecurrenceEditor.durationString(endMs - startMs, allDay),
                )
                values.putNull(CalendarContract.Events.DTEND)
            } else {
                values.put(CalendarContract.Events.DTEND, endMs)
                values.putNull(CalendarContract.Events.DURATION)
            }
        }
        val updated = context.contentResolver.update(eventUri(row.id), values, null, null)
        if (updated == 0) {
            return errorPayload("WRITE_FAILED", "The calendar rejected the update.")
        }
        return JSONObject()
            .put("success", true)
            .put("action", "update")
            .put("scope", "series")
            .put("event_id", row.id)
            .put("title", params.optString("title", row.title ?: ""))
            .put("start", formatOccurrenceStart(startMs, allDay, parseZone))
            .put("end", formatOccurrenceStart(endMs, allDay, parseZone))
            .put("all_day", allDay)
            .toString()
    }

    private fun deleteSeriesEvent(row: CalendarEventRow): String {
        runCatching {
            context.contentResolver.delete(
                CalendarContract.Reminders.CONTENT_URI,
                "${CalendarContract.Reminders.EVENT_ID} = ?",
                arrayOf(row.id.toString()),
            )
        }
        val deleted = context.contentResolver.delete(eventUri(row.id), null, null)
        if (deleted == 0) {
            return errorPayload("WRITE_FAILED", "The calendar rejected the deletion.")
        }
        return JSONObject()
            .put("success", true)
            .put("action", "delete")
            .put("scope", "series")
            .put("event_id", row.id)
            .put("deleted", true)
            .toString()
    }

    private fun splitOccurrenceEvent(
        row: CalendarEventRow,
        occurrence: EventOccurrence,
        action: String,
        params: JSONObject,
    ): String {
        val rule = row.rrule ?: throw ToolError(
            "UNSUPPORTED_RECURRENCE",
            "This event is not recurring and cannot be split.",
        )
        if (!row.rdate.isNullOrBlank()) {
            throw ToolError(
                "UNSUPPORTED_RECURRENCE",
                "This event uses RDATE recurrence, which cannot be split safely. " +
                    "Edit it in the system calendar app instead.",
            )
        }
        if (!row.exrule.isNullOrBlank()) {
            throw ToolError(
                "UNSUPPORTED_RECURRENCE",
                "This event uses EXRULE recurrence, which cannot be split safely. " +
                    "Edit it in the system calendar app instead.",
            )
        }
        val zone = eventZone(row)
        val originalCount = CalendarRecurrenceEditor.originalCount(rule)
        val exdates = CalendarRecurrenceEditor.parseDateList(row.exdate, zone, row.allDay)
            ?: throw ToolError(
                "UNSUPPORTED_RECURRENCE",
                "The event has EXDATE values this tool cannot rewrite safely. " +
                    "Edit it in the system calendar app instead.",
            )
        if (originalCount != null && exdates.isNotEmpty()) {
            throw ToolError(
                "UNSUPPORTED_RECURRENCE",
                "This recurring event combines COUNT with EXDATE, which cannot be split safely. " +
                    "Edit it in the system calendar app instead.",
            )
        }

        if (countExceptionsAfter(row.id, occurrence.startMs) > 0) {
            throw ToolError(
                "UNSUPPORTED_RECURRENCE",
                "This recurring event has modified later occurrences that cannot be re-parented " +
                    "safely. Edit it in the system calendar app instead.",
            )
        }

        val warnings = JSONArray()
        val createdIds = mutableListOf<Long>()
        val createdJson = JSONArray()
        var tailId: Long? = null
        var modifiedId: Long? = null
        try {
            val headCount = if (originalCount != null) {
                countOccurrencesBefore(row.id, row.dtStart, occurrence.startMs) +
                    countExceptionsBefore(row.id, occurrence.startMs)
            } else {
                0
            }
            val headRule = when {
                occurrence.startMs <= row.dtStart -> null
                originalCount != null && headCount <= 0 -> null
                else -> CalendarRecurrenceEditor.headRule(
                    rule,
                    occurrence.startMs,
                    if (originalCount != null) headCount else null,
                )
            }
            val unbounded = CalendarRecurrenceEditor.isUnbounded(rule)
            val nextStart = nextOccurrenceAfter(row.id, occurrence.startMs)
            if (nextStart == null && unbounded) {
                throw ToolError(
                    "UNSUPPORTED_RECURRENCE",
                    "The next occurrence could not be resolved. " +
                        "Edit this event in the system calendar app instead.",
                )
            }
            val remainingCount = if (originalCount != null) {
                originalCount - headCount - 1
            } else {
                null
            }
            if (nextStart == null && remainingCount != null && remainingCount > 0) {
                throw ToolError(
                    "UNSUPPORTED_RECURRENCE",
                    "The continuation occurrence could not be located. " +
                        "Edit this event in the system calendar app instead.",
                )
            }
            val tailRule = if (nextStart != null) {
                CalendarRecurrenceEditor.tailRule(rule, headCount, originalCount)
            } else {
                null
            }
            if (nextStart != null && tailRule == null && originalCount != null) {
                throw ToolError(
                    "UNSUPPORTED_RECURRENCE",
                    "The recurrence count is inconsistent with the calendar data. " +
                        "Edit this event in the system calendar app instead.",
                )
            }

            val occurrenceDuration = (occurrence.endMs - occurrence.startMs)
                .coerceAtLeast(86_400_000L.takeIf { row.allDay } ?: 1L)
            val updateValues = if (action == "update") {
                buildOccurrenceUpdate(row, occurrence, params, zone, occurrenceDuration)
            } else {
                null
            }
            if (action == "update" && updateValues == null) {
                throw ToolError(
                    "INVALID_ARGS",
                    "Provide at least one field to update, or use action='delete'.",
                )
            }

            val headExdates = exdates.filter { it < occurrence.startMs }
            val tailExdates = exdates.filter { it > occurrence.startMs }

            // Create the future part first so a later failure never loses it.
            if (nextStart != null && tailRule != null) {
                val values = tailEventValues(
                    row,
                    nextStart,
                    occurrenceDuration,
                    tailRule,
                    tailExdates,
                )
                val id = insertEvent(values)
                createdIds.add(id)
                createdJson.put(id)
                tailId = id
                copyReminders(row.id, id, row.hasAlarm, warnings)
                copyAuxiliary(row.id, id, warnings)
            }

            if (updateValues != null) {
                val id = insertEvent(updateValues)
                createdIds.add(id)
                createdJson.put(id)
                modifiedId = id
                copyReminders(row.id, id, row.hasAlarm, warnings)
                copyAuxiliary(row.id, id, warnings)
            }

            // Truncate (or remove) the head last.
            if (headRule == null) {
                runCatching {
                    context.contentResolver.delete(
                        CalendarContract.Reminders.CONTENT_URI,
                        "${CalendarContract.Reminders.EVENT_ID} = ?",
                        arrayOf(row.id.toString()),
                    )
                }
                val deleted = context.contentResolver.delete(eventUri(row.id), null, null)
                if (deleted == 0) {
                    throw ToolError(
                        "WRITE_FAILED",
                        "The original event could not be removed.",
                    )
                }
            } else {
                val values = ContentValues().apply {
                    put(CalendarContract.Events.RRULE, headRule)
                    val headEx = CalendarRecurrenceEditor.formatDateList(
                        headExdates,
                        row.allDay,
                    )
                    if (headEx == null) {
                        putNull(CalendarContract.Events.EXDATE)
                    } else {
                        put(CalendarContract.Events.EXDATE, headEx)
                    }
                }
                val updated = context.contentResolver.update(
                    eventUri(row.id),
                    values,
                    null,
                    null,
                )
                if (updated == 0) {
                    throw ToolError(
                        "WRITE_FAILED",
                        "The original event could not be truncated.",
                    )
                }
            }

            return JSONObject()
                .put("success", true)
                .put("action", action)
                .put("scope", "occurrence")
                .put("event_id", row.id)
                .put(
                    "occurrence_start",
                    formatOccurrenceStart(occurrence.startMs, row.allDay, zone),
                )
                .put("head_event_id", if (headRule == null) JSONObject.NULL else row.id)
                .put("tail_event_id", tailId ?: JSONObject.NULL)
                .put("modified_event_id", modifiedId ?: JSONObject.NULL)
                .put("created_event_ids", createdJson)
                .put("warnings", warnings)
                .toString()
        } catch (error: Exception) {
            for (id in createdIds) {
                runCatching { context.contentResolver.delete(eventUri(id), null, null) }
            }
            if (error is ToolError) throw error
            throw ToolError(
                "SPLIT_FAILED",
                error.message ?: "Splitting the recurring event failed.",
            )
        }
    }

    private fun buildOccurrenceUpdate(
        row: CalendarEventRow,
        occurrence: EventOccurrence,
        params: JSONObject,
        zone: ZoneId,
        occurrenceDuration: Long,
    ): ContentValues? {
        val fields = listOf("title", "description", "location", "start", "end", "all_day")
        if (fields.none { params.has(it) }) return null
        val allDay = if (params.has("all_day")) params.optBoolean("all_day") else row.allDay
        val parseZone = if (!allDay && row.allDay) ZoneId.systemDefault() else zone
        val startRaw = params.optString("start").takeIf { it.isNotBlank() }
        val endRaw = params.optString("end").takeIf { it.isNotBlank() }
        if (params.has("all_day") && allDay != row.allDay &&
            startRaw == null && endRaw == null
        ) {
            throw ToolError(
                "INVALID_ARGS",
                "Provide 'start' and 'end' when changing 'all_day'.",
            )
        }
        val startMs = when {
            startRaw == null -> occurrence.startMs
            allDay -> parseAllDayInstant(startRaw!!)
                ?: throw ToolError("INVALID_TIME", "Invalid start date.")
            else -> runCatching { parseTime(startRaw!!, parseZone).toInstant().toEpochMilli() }
                .getOrElse {
                    throw ToolError("INVALID_TIME", it.message ?: "Invalid start time.")
                }
        }
        val endMs = when {
            endRaw != null && allDay -> parseAllDayInstant(endRaw!!)
                ?: throw ToolError("INVALID_TIME", "Invalid end date.")
            endRaw != null -> runCatching {
                parseTime(endRaw!!, parseZone).toInstant().toEpochMilli()
            }.getOrElse {
                throw ToolError("INVALID_TIME", it.message ?: "Invalid end time.")
            }
            allDay -> startMs + occurrenceDuration.coerceAtLeast(86_400_000L)
            else -> startMs + occurrenceDuration
        }
        if (endMs <= startMs) {
            throw ToolError("INVALID_RANGE", "end must be later than start.")
        }

        val values = baseEventValues(row)
        values.put(CalendarContract.Events.DTSTART, startMs)
        values.put(CalendarContract.Events.DTEND, endMs)
        values.put(CalendarContract.Events.ALL_DAY, if (allDay) 1 else 0)
        values.put(
            CalendarContract.Events.EVENT_TIMEZONE,
            if (allDay) "UTC" else parseZone.id,
        )
        values.putNull(CalendarContract.Events.RRULE)
        values.putNull(CalendarContract.Events.RDATE)
        values.putNull(CalendarContract.Events.EXDATE)
        values.putNull(CalendarContract.Events.EXRULE)
        values.putNull(CalendarContract.Events.DURATION)
        if (params.has("title")) {
            values.put(CalendarContract.Events.TITLE, params.optString("title"))
        }
        if (params.has("description")) {
            values.put(CalendarContract.Events.DESCRIPTION, params.optString("description"))
        }
        if (params.has("location")) {
            values.put(CalendarContract.Events.EVENT_LOCATION, params.optString("location"))
        }
        return values
    }

    private fun tailEventValues(
        row: CalendarEventRow,
        nextStart: Long,
        occurrenceDuration: Long,
        tailRule: String,
        tailExdates: List<Long>,
    ): ContentValues {
        val values = baseEventValues(row)
        values.put(CalendarContract.Events.DTSTART, nextStart)
        values.put(
            CalendarContract.Events.DURATION,
            row.duration?.takeIf { it.isNotBlank() }
                ?: CalendarRecurrenceEditor.durationString(occurrenceDuration, row.allDay),
        )
        values.putNull(CalendarContract.Events.DTEND)
        values.put(CalendarContract.Events.RRULE, tailRule)
        val ex = CalendarRecurrenceEditor.formatDateList(tailExdates, row.allDay)
        if (ex == null) {
            values.putNull(CalendarContract.Events.EXDATE)
        } else {
            values.put(CalendarContract.Events.EXDATE, ex)
        }
        values.putNull(CalendarContract.Events.RDATE)
        values.put(
            CalendarContract.Events.EVENT_TIMEZONE,
            row.timeZone ?: if (row.allDay) "UTC" else ZoneId.systemDefault().id,
        )
        return values
    }

    private fun baseEventValues(row: CalendarEventRow): ContentValues = ContentValues().apply {
        put(CalendarContract.Events.CALENDAR_ID, row.calendarId)
        put(CalendarContract.Events.TITLE, row.title)
        put(CalendarContract.Events.DESCRIPTION, row.description)
        put(CalendarContract.Events.EVENT_LOCATION, row.location)
        put(CalendarContract.Events.ALL_DAY, if (row.allDay) 1 else 0)
        put(CalendarContract.Events.EVENT_TIMEZONE, row.timeZone)
        row.endTimeZone?.let { put(CalendarContract.Events.EVENT_END_TIMEZONE, it) }
        row.status?.let { put(CalendarContract.Events.STATUS, it) }
        row.availability?.let { put(CalendarContract.Events.AVAILABILITY, it) }
        row.eventColor?.let { put(CalendarContract.Events.EVENT_COLOR, it) }
        row.eventColorKey?.let { put(CalendarContract.Events.EVENT_COLOR_KEY, it) }
        row.selfAttendeeStatus?.let {
            put(CalendarContract.Events.SELF_ATTENDEE_STATUS, it)
        }
        row.accessLevel?.let { put(CalendarContract.Events.ACCESS_LEVEL, it) }
        put(CalendarContract.Events.HAS_ALARM, if (row.hasAlarm) 1 else 0)
    }

    private fun insertEvent(values: ContentValues): Long {
        val uri = context.contentResolver.insert(
            CalendarContract.Events.CONTENT_URI,
            values,
        ) ?: throw ToolError("INSERT_FAILED", "Failed to create a calendar event.")
        val id = ContentUris.parseId(uri)
        if (id <= 0) {
            throw ToolError("INSERT_FAILED", "Failed to create a calendar event.")
        }
        return id
    }

    private fun copyReminders(
        sourceId: Long,
        targetId: Long,
        sourceHasAlarm: Boolean,
        warnings: JSONArray,
    ) {
        var copied = 0
        runCatching {
            context.contentResolver.query(
                CalendarContract.Reminders.CONTENT_URI,
                arrayOf(
                    CalendarContract.Reminders.MINUTES,
                    CalendarContract.Reminders.METHOD,
                ),
                "${CalendarContract.Reminders.EVENT_ID} = ?",
                arrayOf(sourceId.toString()),
                null,
            )?.use { cursor ->
                while (cursor.moveToNext() && copied < 5) {
                    val values = ContentValues().apply {
                        put(CalendarContract.Reminders.EVENT_ID, targetId)
                        put(CalendarContract.Reminders.MINUTES, cursor.getInt(0))
                        put(
                            CalendarContract.Reminders.METHOD,
                            cursor.intOrNull(1) ?: CalendarContract.Reminders.METHOD_ALERT,
                        )
                    }
                    if (context.contentResolver.insert(
                            CalendarContract.Reminders.CONTENT_URI,
                            values,
                        ) != null
                    ) {
                        copied++
                    }
                }
            }
        }
        if (copied > 0) {
            runCatching {
                context.contentResolver.update(
                    eventUri(targetId),
                    ContentValues().apply {
                        put(CalendarContract.Events.HAS_ALARM, 1)
                    },
                    null,
                    null,
                )
            }
        } else if (sourceHasAlarm) {
            runCatching {
                context.contentResolver.update(
                    eventUri(targetId),
                    ContentValues().apply {
                        put(CalendarContract.Events.HAS_ALARM, 0)
                    },
                    null,
                    null,
                )
            }
            addWarning(
                warnings,
                "Reminders could not be copied to the new event record.",
            )
        }
    }

    private fun copyAuxiliary(sourceId: Long, targetId: Long, warnings: JSONArray) {
        copyExtendedProperties(sourceId, targetId, warnings)
        copyAttendees(sourceId, targetId, warnings)
    }

    private fun copyExtendedProperties(
        sourceId: Long,
        targetId: Long,
        warnings: JSONArray,
    ) {
        var existing = 0
        var copied = 0
        runCatching {
            context.contentResolver.query(
                CalendarContract.ExtendedProperties.CONTENT_URI,
                arrayOf(
                    CalendarContract.ExtendedProperties.NAME,
                    CalendarContract.ExtendedProperties.VALUE,
                ),
                "${CalendarContract.ExtendedProperties.EVENT_ID} = ?",
                arrayOf(sourceId.toString()),
                null,
            )?.use { cursor ->
                existing = cursor.count
                while (cursor.moveToNext()) {
                    val values = ContentValues().apply {
                        put(CalendarContract.ExtendedProperties.EVENT_ID, targetId)
                        put(
                            CalendarContract.ExtendedProperties.NAME,
                            cursor.getString(0),
                        )
                        put(
                            CalendarContract.ExtendedProperties.VALUE,
                            cursor.getString(1),
                        )
                    }
                    if (context.contentResolver.insert(
                            CalendarContract.ExtendedProperties.CONTENT_URI,
                            values,
                        ) != null
                    ) {
                        copied++
                    }
                }
            }
        }
        if (existing > copied) {
            addWarning(
                warnings,
                "Extended calendar properties could not be copied to the new event record.",
            )
        }
    }

    private fun copyAttendees(sourceId: Long, targetId: Long, warnings: JSONArray) {
        var existing = 0
        var copied = 0
        runCatching {
            context.contentResolver.query(
                CalendarContract.Attendees.CONTENT_URI,
                arrayOf(
                    CalendarContract.Attendees.ATTENDEE_EMAIL,
                    CalendarContract.Attendees.ATTENDEE_NAME,
                    CalendarContract.Attendees.ATTENDEE_RELATIONSHIP,
                    CalendarContract.Attendees.ATTENDEE_TYPE,
                    CalendarContract.Attendees.ATTENDEE_STATUS,
                ),
                "${CalendarContract.Attendees.EVENT_ID} = ?",
                arrayOf(sourceId.toString()),
                null,
            )?.use { cursor ->
                existing = cursor.count
                while (cursor.moveToNext()) {
                    val email = cursor.getString(0) ?: continue
                    val values = ContentValues().apply {
                        put(CalendarContract.Attendees.EVENT_ID, targetId)
                        put(CalendarContract.Attendees.ATTENDEE_EMAIL, email)
                        put(
                            CalendarContract.Attendees.ATTENDEE_NAME,
                            cursor.stringOrNull(1),
                        )
                        put(
                            CalendarContract.Attendees.ATTENDEE_RELATIONSHIP,
                            cursor.intOrNull(2)
                                ?: CalendarContract.Attendees.RELATIONSHIP_ATTENDEE,
                        )
                        put(
                            CalendarContract.Attendees.ATTENDEE_TYPE,
                            cursor.intOrNull(3)
                                ?: CalendarContract.Attendees.TYPE_REQUIRED,
                        )
                        put(
                            CalendarContract.Attendees.ATTENDEE_STATUS,
                            cursor.intOrNull(4)
                                ?: CalendarContract.Attendees.ATTENDEE_STATUS_NONE,
                        )
                    }
                    if (context.contentResolver.insert(
                            CalendarContract.Attendees.CONTENT_URI,
                            values,
                        ) != null
                    ) {
                        copied++
                    }
                }
            }
        }
        if (existing > copied) {
            addWarning(
                warnings,
                "Calendar attendees could not be copied to the new event record.",
            )
        }
    }

    private fun addWarning(warnings: JSONArray, message: String) {
        for (index in 0 until warnings.length()) {
            if (warnings.optString(index) == message) return
        }
        warnings.put(message)
    }

    private fun eventUri(id: Long): Uri =
        ContentUris.withAppendedId(CalendarContract.Events.CONTENT_URI, id)

    private fun eventZone(row: CalendarEventRow): ZoneId {
        if (row.allDay) return ZoneOffset.UTC
        val raw = row.timeZone
        if (raw.isNullOrBlank()) return ZoneId.systemDefault()
        return runCatching { ZoneId.of(raw) }.getOrDefault(ZoneId.systemDefault())
    }

    private fun eventDurationMs(row: CalendarEventRow): Long {
        CalendarRecurrenceEditor.parseDurationMillis(row.duration)?.let {
            if (it > 0) return it
        }
        val delta = row.dtEnd - row.dtStart
        if (delta > 0) return delta
        return if (row.allDay) 86_400_000L else 3_600_000L
    }

    private fun parseAllDayInstant(raw: String): Long? {
        val text = raw.trim()
        text.toLongOrNull()?.let { return it }
        runCatching {
            return LocalDate.parse(text)
                .atStartOfDay(ZoneOffset.UTC)
                .toInstant()
                .toEpochMilli()
        }
        runCatching {
            return parseTime(text, ZoneOffset.UTC)
                .toLocalDate()
                .atStartOfDay(ZoneOffset.UTC)
                .toInstant()
                .toEpochMilli()
        }
        return null
    }

    private fun formatOccurrenceStart(
        millis: Long,
        allDay: Boolean,
        zone: ZoneId,
    ): String = if (allDay) {
        Instant.ofEpochMilli(millis).atZone(ZoneOffset.UTC).toLocalDate().toString()
    } else {
        Instant.ofEpochMilli(millis).atZone(zone).withNano(0).toString()
    }

    // ---------------------------------------------------------------------
    // Alarm clock
    // ---------------------------------------------------------------------

    private fun handleSetAlarm(argsJson: String, result: MethodChannel.Result) {
        mainHandler.post {
            val params = runCatching { JSONObject(argsJson) }.getOrElse {
                result.success(errorPayload("INVALID_ARGS", "Invalid alarm arguments."))
                return@post
            }
            val daysValue: Any? = when (val raw = params.valueOrNull("days")) {
                is JSONArray -> (0 until raw.length()).map { raw.opt(it) }
                else -> raw
            }
            when (val parsed = AlarmRequestParser.parse(
                hour = params.valueOrNull("hour"),
                minute = params.valueOrNull("minute"),
                days = daysValue,
                label = params.valueOrNull("label"),
                vibrate = params.valueOrNull("vibrate"),
            )) {
                is AlarmParseResult.Failure ->
                    result.success(errorPayload(parsed.code, parsed.message))
                is AlarmParseResult.Success -> dispatchAlarm(parsed.request, result)
            }
        }
    }

    private fun dispatchAlarm(request: AlarmRequest, result: MethodChannel.Result) {
        val activity = attachedActivity
        if (activity == null) {
            result.success(
                errorPayload("FOREGROUND_REQUIRED", "Open Kelivo to set an alarm."),
            )
            return
        }

        val intent = buildAlarmIntent(request)
        val resolved = context.packageManager.resolveActivity(
            intent,
            PackageManager.MATCH_DEFAULT_ONLY,
        )
        if (resolved == null) {
            result.success(
                errorPayload(
                    "NO_ALARM_APP",
                    "No Clock app that supports setting alarms is installed.",
                ),
            )
            return
        }

        try {
            activity.startActivity(intent)
        } catch (e: ActivityNotFoundException) {
            result.success(
                errorPayload("NO_ALARM_APP", "No Clock app can set this alarm."),
            )
            return
        } catch (e: SecurityException) {
            result.success(
                errorPayload(
                    "ALARM_PERMISSION_DENIED",
                    "The Clock app rejected the alarm request.",
                ),
            )
            return
        } catch (e: Exception) {
            result.success(
                errorPayload(
                    "EXECUTION_ERROR",
                    e.message ?: "Failed to open the Clock app.",
                ),
            )
            return
        }

        val payload = JSONObject()
            .put("dispatched", true)
            .put("handler", resolved.activityInfo?.packageName ?: JSONObject.NULL)
            .put("time", AlarmRequestParser.formatTime(request.hour, request.minute))
            .put("hour", request.hour)
            .put("minute", request.minute)
            .put("repeat", if (request.repeats) "weekly" else "once")
            .put(
                "days",
                JSONArray(request.days.map { AlarmRequestParser.calendarDayToName(it) }),
            )
            .put("label", request.label ?: JSONObject.NULL)
            .put("vibrate", request.vibrate ?: JSONObject.NULL)
            .put("skip_ui_requested", true)
            .put(
                "note",
                "The alarm request was handed to the Clock app. Android does not report " +
                    "whether the alarm was saved. If the Clock app opened its editor instead " +
                    "of saving silently, ask the user to confirm there. Otherwise say the " +
                    "alarm was requested, not guaranteed.",
            )
        result.success(payload.toString())
    }

    private fun buildAlarmIntent(request: AlarmRequest): Intent =
        Intent(AlarmClock.ACTION_SET_ALARM).apply {
            putExtra(AlarmClock.EXTRA_HOUR, request.hour)
            putExtra(AlarmClock.EXTRA_MINUTES, request.minute)
            putExtra(AlarmClock.EXTRA_SKIP_UI, true)
            request.label?.let { putExtra(AlarmClock.EXTRA_MESSAGE, it) }
            request.vibrate?.let { putExtra(AlarmClock.EXTRA_VIBRATE, it) }
            if (request.days.isNotEmpty()) {
                putIntegerArrayListExtra(
                    AlarmClock.EXTRA_DAYS,
                    ArrayList(request.days),
                )
            }
        }

    // ---------------------------------------------------------------------
    // SMS
    // ---------------------------------------------------------------------

    private fun hasSmsPermission(): Boolean =
        ContextCompat.checkSelfPermission(context, Manifest.permission.READ_SMS) ==
            PackageManager.PERMISSION_GRANTED &&
            ContextCompat.checkSelfPermission(context, Manifest.permission.SEND_SMS) ==
            PackageManager.PERMISSION_GRANTED

    private fun requestSmsPermission(result: MethodChannel.Result) {
        if (hasSmsPermission()) {
            result.success(true)
            return
        }
        if (pendingSmsPermissionCallback != null ||
            pendingCalendarPermissionCallback != null ||
            pendingLocationPermissionCallback != null
        ) {
            result.success(false)
            return
        }
        if (attachedActivity == null) {
            result.success(false)
            return
        }
        pendingSmsPermissionCallback = { granted -> result.success(granted) }
        ActivityCompat.requestPermissions(
            activity,
            arrayOf(Manifest.permission.READ_SMS, Manifest.permission.SEND_SMS),
            SMS_PERMISSION_REQUEST_CODE,
        )
    }

    private fun handleSmsTool(argsJson: String, result: MethodChannel.Result) {
        val params = runCatching { JSONObject(argsJson) }.getOrElse {
            result.success(errorPayload("INVALID_ARGS", "Invalid SMS arguments."))
            return
        }
        val action = params.optString("action").trim().lowercase()
        if (action != "read" && action != "send") {
            result.success(errorPayload("INVALID_ARGS", "'action' must be 'read' or 'send'."))
            return
        }
        if (!hasSmsPermission()) {
            result.success(
                errorPayload(
                    "NO_PERMISSION",
                    "SMS permissions are not granted. Allow them in system settings; " +
                        "on Android 13+ allow restricted settings for Kelivo if needed.",
                ),
            )
            return
        }
        runAsync(result) {
            if (action == "read") readSms(params) else sendSms(params)
        }
    }

    private fun readSms(params: JSONObject): String {
        val limit = SmsToolParser.parseReadLimit(params.opt("limit"))
        val address = params.optString("address").trim().takeIf { it.isNotEmpty() }
        val query = params.optString("query").trim().takeIf { it.isNotEmpty() }
        val projection = arrayOf(
            Telephony.Sms._ID,
            Telephony.Sms.ADDRESS,
            Telephony.Sms.BODY,
            Telephony.Sms.DATE,
            Telephony.Sms.READ,
        )
        val selectionParts = mutableListOf<String>()
        val selectionArgs = mutableListOf<String>()
        if (address != null) {
            selectionParts.add("${Telephony.Sms.ADDRESS} = ?")
            selectionArgs.add(address)
        }
        if (query != null) {
            selectionParts.add("${Telephony.Sms.BODY} LIKE ? ESCAPE '\\'")
            selectionArgs.add("%${escapeLike(query)}%")
        }
        val selection = selectionParts.takeIf { it.isNotEmpty() }?.joinToString(" AND ")
        val messages = JSONArray()
        try {
            context.contentResolver.query(
                Telephony.Sms.Inbox.CONTENT_URI,
                projection,
                selection,
                selectionArgs.takeIf { it.isNotEmpty() }?.toTypedArray(),
                "${Telephony.Sms.DATE} DESC",
            )?.use { cursor ->
                while (cursor.moveToNext() && messages.length() < limit) {
                    val date = cursor.getLong(3)
                    messages.put(
                        JSONObject()
                            .put("id", cursor.getLong(0))
                            .put("address", cursor.getString(1) ?: "")
                            .put("body", cursor.getString(2) ?: "")
                            .put(
                                "date",
                                Instant.ofEpochMilli(date)
                                    .atZone(ZoneId.systemDefault())
                                    .withNano(0)
                                    .toString(),
                            )
                            .put("read", cursor.getInt(4) == 1),
                    )
                }
            }
        } catch (e: SecurityException) {
            return errorPayload(
                "NO_PERMISSION",
                "SMS permission was revoked. Allow it in system settings and try again.",
            )
        } catch (e: Exception) {
            return errorPayload(
                "READ_FAILED",
                e.message ?: "Could not read the SMS inbox.",
            )
        }
        return JSONObject()
            .put("count", messages.length())
            .put("messages", messages)
            .toString()
    }

    private fun sendSms(params: JSONObject): String {
        val recipients: Any? = when (val raw = params.opt("to")) {
            is JSONArray -> (0 until raw.length()).map { raw.opt(it) }
            else -> raw
        }
        val parsed = SmsToolParser.parseSend(recipients, params.opt("body"))
        if (parsed is SmsParseResult.Failure) {
            return errorPayload(parsed.code, parsed.message)
        }
        val request = (parsed as SmsParseResult.Success).request
        val smsManager = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            context.getSystemService(SmsManager::class.java)
        } else {
            @Suppress("DEPRECATION")
            SmsManager.getDefault()
        } ?: return errorPayload("SMS_UNAVAILABLE", "SMS service is unavailable.")

        val results = JSONArray()
        var dispatched = 0
        for (recipient in request.recipients) {
            try {
                val parts = smsManager.divideMessage(request.body)
                if (parts.size > 1) {
                    smsManager.sendMultipartTextMessage(
                        recipient,
                        null,
                        parts,
                        null,
                        null,
                    )
                } else {
                    smsManager.sendTextMessage(recipient, null, request.body, null, null)
                }
                dispatched++
                results.put(JSONObject().put("to", recipient).put("dispatched", true))
            } catch (e: Exception) {
                results.put(
                    JSONObject()
                        .put("to", recipient)
                        .put("dispatched", false)
                        .put("error", e.message ?: "send_failed"),
                )
            }
        }
        return JSONObject()
            .put("dispatched", dispatched)
            .put("count", request.recipients.size)
            .put("results", results)
            .put(
                "note",
                "SMS dispatch requested. Android does not guarantee delivery; " +
                    "check the Messages app for failures.",
            )
            .toString()
    }

    private fun escapeLike(value: String): String =
        value.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")

    // ---------------------------------------------------------------------
    // Files
    // ---------------------------------------------------------------------

    private fun hasFileAccess(): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Environment.isExternalStorageManager()
        } else {
            ContextCompat.checkSelfPermission(
                context,
                Manifest.permission.WRITE_EXTERNAL_STORAGE,
            ) == PackageManager.PERMISSION_GRANTED
        }

    private fun openFileAccessSettings() {
        val activity = attachedActivity ?: return
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                activity.startActivity(
                    Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION)
                        .setData(Uri.fromParts("package", context.packageName, null)),
                )
            } else {
                activity.startActivity(
                    Intent(
                        Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        Uri.fromParts("package", context.packageName, null),
                    ),
                )
            }
        } catch (_: ActivityNotFoundException) {
            runCatching {
                activity.startActivity(
                    Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION),
                )
            }
        } catch (_: Exception) {
            // The settings page is unavailable; the tool still reports NO_PERMISSION.
        }
    }

    private fun handleFilesTool(argsJson: String, result: MethodChannel.Result) {
        val params = runCatching { JSONObject(argsJson) }.getOrElse {
            result.success(errorPayload("INVALID_ARGS", "Invalid file arguments."))
            return
        }
        if (!hasFileAccess()) {
            result.success(
                errorPayload(
                    "NO_PERMISSION",
                    "All files access is not granted. Allow it in system settings for Kelivo.",
                ),
            )
            return
        }
        val action = params.optString("action").trim().lowercase()
        if (action !in setOf(
                "list",
                "read",
                "write",
                "mkdir",
                "copy",
                "move",
                "delete",
            )
        ) {
            result.success(errorPayload("INVALID_ARGS", "Unknown file action."))
            return
        }
        runAsync(result) { executeFileAction(action, params) }
    }

    private fun executeFileAction(action: String, params: JSONObject): String {
        val root = Environment.getExternalStorageDirectory()
        return try {
            val file = FilesTool.resolve(params.optString("path"), root)
            when (action) {
                "list" -> {
                    val (entries, truncated) = FilesTool.list(
                        file,
                        FilesTool.parseLimit(params.opt("limit")),
                    )
                    val array = JSONArray()
                    for (entry in entries) array.put(fileEntry(entry))
                    JSONObject()
                        .put("path", file.path)
                        .put("count", entries.size)
                        .put("truncated", truncated)
                        .put("entries", array)
                        .toString()
                }
                "read" -> {
                    val (text, truncated) = FilesTool.readText(file)
                    JSONObject()
                        .put("path", file.path)
                        .put("size", file.length())
                        .put("truncated", truncated)
                        .put("text", text)
                        .toString()
                }
                "write" -> {
                    if (!params.has("content")) {
                        return errorPayload("INVALID_ARGS", "'content' is required.")
                    }
                    val created = FilesTool.writeText(
                        file,
                        params.optString("content"),
                        params.optBoolean("overwrite", false),
                    )
                    JSONObject()
                        .put("path", file.path)
                        .put("size", file.length())
                        .put("created", created)
                        .toString()
                }
                "mkdir" -> {
                    val created = FilesTool.mkdir(
                        file,
                        params.optBoolean("recursive", false),
                    )
                    JSONObject()
                        .put("path", file.path)
                        .put("created", created)
                        .toString()
                }
                "copy", "move" -> {
                    val destinationRaw = params.optString("destination").trim()
                    if (destinationRaw.isEmpty()) {
                        return errorPayload(
                            "INVALID_ARGS",
                            "'destination' is required.",
                        )
                    }
                    val destination = FilesTool.resolve(destinationRaw, root)
                    val overwrite = params.optBoolean("overwrite", false)
                    if (action == "copy") {
                        FilesTool.copy(file, destination, overwrite)
                    } else {
                        FilesTool.move(file, destination, overwrite)
                    }
                    JSONObject()
                        .put("source", file.path)
                        .put("destination", destination.path)
                        .put("action", action)
                        .toString()
                }
                "delete" -> {
                    val rootCanonical = runCatching { root.canonicalFile }.getOrNull()
                    val androidDirectory = rootCanonical?.let {
                        runCatching { File(it, "Android").canonicalFile }.getOrNull()
                    }
                    if ((rootCanonical != null &&
                            file.canonicalPath == rootCanonical.path) ||
                        (androidDirectory != null &&
                            file.canonicalPath == androidDirectory.path)
                    ) {
                        return errorPayload(
                            "INVALID_ARGS",
                            "Refusing to delete the shared root or the Android directory.",
                        )
                    }
                    FilesTool.delete(file, params.optBoolean("recursive", false))
                    JSONObject()
                        .put("path", file.path)
                        .put("deleted", true)
                        .toString()
                }
                else -> errorPayload("INVALID_ARGS", "Unknown file action.")
            }
        } catch (e: FilesToolException) {
            errorPayload(e.code, e.message)
        }
    }

    private fun fileEntry(file: File): JSONObject = JSONObject()
        .put("name", file.name)
        .put("path", file.path)
        .put("is_dir", file.isDirectory)
        .put("size", file.length())
        .put(
            "modified",
            Instant.ofEpochMilli(file.lastModified())
                .atZone(ZoneId.systemDefault())
                .withNano(0)
                .toString(),
        )

    private fun handleInstalledAppsTool(arguments: String, result: MethodChannel.Result) {
        runAsync(result) { InstalledAppsTool.list(context, arguments) }
    }

    /**
     * 提醒偏移(事件开始前多少分钟). 兼容数组、单个数字/字符串; 负值按绝对值处理,
     * 去重后最多保留 5 条.
     */
    private fun parseReminderMinutes(raw: Any?): List<Int> {
        if (raw == null || raw == JSONObject.NULL) return emptyList()
        val items: List<Any?> = when (raw) {
            is JSONArray -> (0 until raw.length()).map { raw.opt(it) }
            else -> listOf(raw)
        }
        val minutes = LinkedHashSet<Int>()
        for (item in items) {
            val value = when (item) {
                is Number -> item.toDouble()
                is String -> item.trim().toDoubleOrNull()
                else -> null
            } ?: continue
            if (value.isNaN() || value.isInfinite()) continue
            // 用 Double 中转: Math.abs(Int.MIN_VALUE) 仍是负数, 会被当成"事件开始之后"提醒.
            minutes.add(Math.abs(value).coerceAtMost(40320.0).toInt()) // 上限 4 周
            if (minutes.size == 5) break
        }
        return minutes.toList()
    }

    /** 写入提醒, 返回实际成功写入的偏移分钟数. */
    private fun insertReminders(eventId: Long, minutes: List<Int>): List<Int> {
        if (minutes.isEmpty()) return emptyList()
        val saved = mutableListOf<Int>()
        for (minute in minutes) {
            val values = ContentValues().apply {
                put(CalendarContract.Reminders.EVENT_ID, eventId)
                put(CalendarContract.Reminders.MINUTES, minute)
                put(CalendarContract.Reminders.METHOD, CalendarContract.Reminders.METHOD_ALERT)
            }
            val inserted = runCatching {
                context.contentResolver.insert(CalendarContract.Reminders.CONTENT_URI, values)
            }.getOrNull()
            if (inserted != null) saved.add(minute)
        }
        return saved
    }

    private fun getDefaultCalendarId(): Long? {
        val projection = arrayOf(CalendarContract.Calendars._ID)
        val writableArgs = arrayOf(CalendarContract.Calendars.CAL_ACCESS_CONTRIBUTOR.toString())
        val writableSelection =
            "${CalendarContract.Calendars.CALENDAR_ACCESS_LEVEL} >= ?"

        // Prefer the phone's local calendar so events created by the assistant
        // stay editable by calendar_modify, which only supports local calendars.
        // Do not require SYNC_EVENTS here: some OEM local accounts keep it off.
        val localSelection =
            "$writableSelection AND (" +
                "LOWER(${CalendarContract.Calendars.ACCOUNT_TYPE}) LIKE '%local%' OR " +
                "LOWER(${CalendarContract.Calendars.ACCOUNT_NAME}) = 'local'" +
                ")"
        context.contentResolver.query(
            CalendarContract.Calendars.CONTENT_URI,
            projection,
            "$localSelection AND ${CalendarContract.Calendars.IS_PRIMARY} = 1",
            writableArgs,
            null,
        )?.use { cursor ->
            if (cursor.moveToFirst()) return cursor.getLong(0)
        }
        context.contentResolver.query(
            CalendarContract.Calendars.CONTENT_URI,
            projection,
            localSelection,
            writableArgs,
            "${CalendarContract.Calendars.VISIBLE} DESC, ${CalendarContract.Calendars.IS_PRIMARY} DESC",
        )?.use { cursor ->
            if (cursor.moveToFirst()) return cursor.getLong(0)
        }

        // Fall back to the previous default when no local calendar is available.
        val syncSelection = "$writableSelection AND ${CalendarContract.Calendars.SYNC_EVENTS} = 1"
        context.contentResolver.query(
            CalendarContract.Calendars.CONTENT_URI,
            projection,
            "$syncSelection AND ${CalendarContract.Calendars.IS_PRIMARY} = 1",
            writableArgs,
            null,
        )?.use { cursor ->
            if (cursor.moveToFirst()) return cursor.getLong(0)
        }
        context.contentResolver.query(
            CalendarContract.Calendars.CONTENT_URI,
            projection,
            syncSelection,
            writableArgs,
            "${CalendarContract.Calendars.VISIBLE} DESC",
        )?.use { cursor ->
            if (cursor.moveToFirst()) return cursor.getLong(0)
        }
        return null
    }

    // ---------------------------------------------------------------------
    // Time parsing
    // ---------------------------------------------------------------------

    /**
     * 依次尝试: epoch 毫秒 -> 带偏移日期时间 -> Instant -> 本地日期时间 -> 本地日期(当天 0 点).
     */
    private fun parseTime(raw: String, zone: ZoneId): ZonedDateTime {
        val text = raw.trim()
        text.toLongOrNull()?.let { return Instant.ofEpochMilli(it).atZone(zone) }
        runCatching { return OffsetDateTime.parse(text).atZoneSameInstant(zone) }
        runCatching { return Instant.parse(text).atZone(zone) }
        runCatching { return LocalDateTime.parse(text).atZone(zone) }
        runCatching { return LocalDate.parse(text).atStartOfDay(zone) }
        error("Invalid time format: '$text'. Use ISO-8601 date/date-time or epoch milliseconds.")
    }
}

private fun Cursor.intOrNull(index: Int): Int? = if (isNull(index)) null else getInt(index)

private fun Cursor.stringOrNull(index: Int): String? =
    if (isNull(index)) null else getString(index)

private fun JSONObject.valueOrNull(name: String): Any? =
    if (!has(name) || isNull(name)) null else opt(name)
