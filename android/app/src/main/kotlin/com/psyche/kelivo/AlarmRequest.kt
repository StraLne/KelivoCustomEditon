package com.psyche.kelivo

import java.util.Calendar
import java.util.Locale

/**
 * Parsed alarm arguments. Kept free of Android imports so it can be tested with
 * plain JUnit, like [CalendarRecurrenceEditor].
 */
internal data class AlarmRequest(
    val hour: Int,
    val minute: Int,
    /** java.util.Calendar day constants, normalized Monday..Sunday. */
    val days: List<Int>,
    val label: String?,
    /** null means "leave the Clock app default". */
    val vibrate: Boolean?,
) {
    val repeats: Boolean get() = days.isNotEmpty()
}

internal sealed interface AlarmParseResult {
    data class Success(val request: AlarmRequest) : AlarmParseResult

    data class Failure(val code: String, val message: String) : AlarmParseResult
}

internal object AlarmRequestParser {
    const val MAX_LABEL_LENGTH = 100

    private val dayOrder = listOf(
        Calendar.MONDAY,
        Calendar.TUESDAY,
        Calendar.WEDNESDAY,
        Calendar.THURSDAY,
        Calendar.FRIDAY,
        Calendar.SATURDAY,
        Calendar.SUNDAY,
    )

    fun parse(
        hour: Any?,
        minute: Any?,
        days: Any?,
        label: Any?,
        vibrate: Any?,
    ): AlarmParseResult {
        if (hour == null || minute == null) {
            return AlarmParseResult.Failure(
                "MISSING_REQUIRED",
                "Both 'hour' and 'minute' are required.",
            )
        }
        val parsedHour = parseInteger(hour)
        if (parsedHour == null || parsedHour !in 0..23) {
            return AlarmParseResult.Failure(
                "INVALID_ARGS",
                "'hour' must be an integer from 0 to 23.",
            )
        }
        val parsedMinute = parseInteger(minute)
        if (parsedMinute == null || parsedMinute !in 0..59) {
            return AlarmParseResult.Failure(
                "INVALID_ARGS",
                "'minute' must be an integer from 0 to 59.",
            )
        }

        val dayValues: List<*> = when (days) {
            null -> emptyList<Any?>()
            is List<*> -> days
            is Array<*> -> days.toList()
            is Iterable<*> -> days.toList()
            else -> return AlarmParseResult.Failure(
                "INVALID_ARGS",
                "'days' must be an array of mon..sun.",
            )
        }
        val mappedDays = LinkedHashSet<Int>()
        for (item in dayValues) {
            if (item == null) continue
            if (item !is String) {
                return AlarmParseResult.Failure(
                    "INVALID_ARGS",
                    "'days' must contain only mon..sun strings.",
                )
            }
            val day = dayToCalendar(item) ?: return AlarmParseResult.Failure(
                "INVALID_ARGS",
                "Unknown weekday '$item'. Use mon, tue, wed, thu, fri, sat, sun.",
            )
            mappedDays.add(day)
        }
        val normalizedDays = dayOrder.filter { it in mappedDays }

        val parsedLabel = when (label) {
            null -> null
            is String -> {
                val text = label.replace(Regex("[\\r\\n]+"), " ").trim()
                when {
                    text.isEmpty() -> null
                    text.length > MAX_LABEL_LENGTH -> return AlarmParseResult.Failure(
                        "INVALID_ARGS",
                        "'label' must be at most $MAX_LABEL_LENGTH characters.",
                    )
                    else -> text
                }
            }
            else -> return AlarmParseResult.Failure(
                "INVALID_ARGS",
                "'label' must be a string.",
            )
        }

        val parsedVibrate = when (vibrate) {
            null -> null
            is Boolean -> vibrate
            is String -> when (vibrate.trim().lowercase(Locale.US)) {
                "true" -> true
                "false" -> false
                else -> return AlarmParseResult.Failure(
                    "INVALID_ARGS",
                    "'vibrate' must be a boolean.",
                )
            }
            else -> return AlarmParseResult.Failure(
                "INVALID_ARGS",
                "'vibrate' must be a boolean.",
            )
        }

        return AlarmParseResult.Success(
            AlarmRequest(
                hour = parsedHour,
                minute = parsedMinute,
                days = normalizedDays,
                label = parsedLabel,
                vibrate = parsedVibrate,
            ),
        )
    }

    /** Accepts mon/monday .. sun/sunday, case-insensitive. */
    fun dayToCalendar(name: String): Int? = when (name.trim().lowercase(Locale.US)) {
        "mon", "monday" -> Calendar.MONDAY
        "tue", "tues", "tuesday" -> Calendar.TUESDAY
        "wed", "weds", "wednesday" -> Calendar.WEDNESDAY
        "thu", "thur", "thurs", "thursday" -> Calendar.THURSDAY
        "fri", "friday" -> Calendar.FRIDAY
        "sat", "saturday" -> Calendar.SATURDAY
        "sun", "sunday" -> Calendar.SUNDAY
        else -> null
    }

    fun calendarDayToName(value: Int): String = when (value) {
        Calendar.MONDAY -> "mon"
        Calendar.TUESDAY -> "tue"
        Calendar.WEDNESDAY -> "wed"
        Calendar.THURSDAY -> "thu"
        Calendar.FRIDAY -> "fri"
        Calendar.SATURDAY -> "sat"
        Calendar.SUNDAY -> "sun"
        else -> ""
    }

    fun formatTime(hour: Int, minute: Int): String =
        String.format(Locale.US, "%02d:%02d", hour, minute)

    private fun parseInteger(raw: Any): Int? = when (raw) {
        is Int -> raw
        is Long -> if (raw in Int.MIN_VALUE..Int.MAX_VALUE) raw.toInt() else null
        is Double -> if (raw % 1.0 == 0.0 &&
            raw >= Int.MIN_VALUE.toDouble() &&
            raw <= Int.MAX_VALUE.toDouble()
        ) {
            raw.toInt()
        } else {
            null
        }
        is Float -> if (raw % 1.0f == 0.0f) raw.toInt() else null
        is String -> raw.trim().toIntOrNull()
        else -> null
    }
}