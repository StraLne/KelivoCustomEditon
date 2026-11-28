package com.psyche.kelivo

import java.time.Instant
import java.time.LocalDate
import java.time.LocalDateTime
import java.time.ZoneId
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.util.LinkedHashMap

/**
 * Pure RFC 5545 recurrence helpers used when one occurrence is split out of a
 * recurring event.
 *
 * The calendar provider stores RRULE/RDATE/EXDATE as RFC 5545 strings. This
 * editor only rewrites those strings; it never touches the provider, so it can
 * be unit tested without Android.
 */
object CalendarRecurrenceEditor {
    private val utcDateTime: DateTimeFormatter =
        DateTimeFormatter.ofPattern("yyyyMMdd'T'HHmmss'Z'").withZone(ZoneOffset.UTC)
    private val utcDate: DateTimeFormatter =
        DateTimeFormatter.ofPattern("yyyyMMdd").withZone(ZoneOffset.UTC)
    private val durationPattern =
        Regex("^P(?:(\\d+)W)?(?:(\\d+)D)?(?:T(?:(\\d+)H)?(?:(\\d+)M)?(?:(\\d+)S)?)?$")
    private val basicDateTime =
        DateTimeFormatter.ofPattern("yyyyMMdd'T'HHmmss")

    fun parseComponents(rrule: String): LinkedHashMap<String, String> {
        val out = LinkedHashMap<String, String>()
        for (part in rrule.split(';')) {
            val trimmed = part.trim()
            if (trimmed.isEmpty()) continue
            val separator = trimmed.indexOf('=')
            if (separator <= 0) continue
            out[trimmed.substring(0, separator).uppercase()] =
                trimmed.substring(separator + 1)
        }
        return out
    }

    fun originalCount(rrule: String): Int? =
        parseComponents(rrule)["COUNT"]?.toIntOrNull()

    fun isUnbounded(rrule: String): Boolean {
        val components = parseComponents(rrule)
        return components["COUNT"] == null && components["UNTIL"] == null
    }

    /**
     * Rewrites the head rule so it stops before [targetStartMs].
     *
     * [headCount] is the number of occurrences strictly before the target and
     * is required when the rule uses COUNT. Returns null when the head would
     * contain no occurrences.
     */
    fun headRule(rrule: String, targetStartMs: Long, headCount: Int?): String? {
        val components = parseComponents(rrule)
        if (components["COUNT"] != null) {
            val keep = headCount ?: return null
            if (keep <= 0) return null
            components["COUNT"] = keep.toString()
            components.remove("UNTIL")
        } else {
            // UNTIL is inclusive, so stop one second before the target.
            components["UNTIL"] = formatUtcDateTime(targetStartMs - 1_000L)
            components.remove("COUNT")
        }
        return join(components)
    }

    /**
     * Builds the continuation rule for the part after the target occurrence.
     * Returns null when the original COUNT is exhausted.
     */
    fun tailRule(rrule: String, headCount: Int, originalCount: Int?): String? {
        val components = parseComponents(rrule)
        if (originalCount != null) {
            val remaining = originalCount - headCount - 1
            if (remaining <= 0) return null
            components["COUNT"] = remaining.toString()
            components.remove("UNTIL")
        }
        return join(components)
    }

    fun join(components: Map<String, String>): String =
        components.entries.joinToString(";") { "${it.key}=${it.value}" }

    fun formatUtcDateTime(millis: Long): String =
        utcDateTime.format(Instant.ofEpochMilli(millis))

    fun formatUtcDate(millis: Long): String =
        utcDate.format(Instant.ofEpochMilli(millis))

    /** Parses an RFC 5545 duration such as `P1D`, `PT1H30M` or `P1W`. */
    fun parseDurationMillis(raw: String?): Long? {
        val text = raw?.trim()?.uppercase() ?: return null
        if (text.isEmpty()) return null
        val match = durationPattern.matchEntire(text) ?: return null
        val values = match.groupValues
        val weeks = values[1].toLongOrNull() ?: 0L
        val days = values[2].toLongOrNull() ?: 0L
        val hours = values[3].toLongOrNull() ?: 0L
        val minutes = values[4].toLongOrNull() ?: 0L
        val seconds = values[5].toLongOrNull() ?: 0L
        val totalMinutes = ((weeks * 7 + days) * 24 + hours) * 60 + minutes
        return totalMinutes * 60_000L + seconds * 1_000L
    }

    fun durationString(millis: Long, allDay: Boolean): String {
        if (allDay) {
            val days = (millis / 86_400_000L).coerceAtLeast(1L)
            return "P${days}D"
        }
        val totalSeconds = (millis / 1_000L).coerceAtLeast(1L)
        val days = totalSeconds / 86_400L
        val hours = (totalSeconds % 86_400L) / 3_600L
        val minutes = (totalSeconds % 3_600L) / 60L
        val seconds = totalSeconds % 60L
        return "P${days}DT${hours}H${minutes}M${seconds}S"
    }

    /**
     * Parses a comma-separated RFC 5545 date/date-time list. Returns null when
     * any value is not a format this editor can rewrite safely.
     */
    fun parseDateList(raw: String?, zone: ZoneId, allDay: Boolean): List<Long>? {
        val text = raw?.trim()
        if (text.isNullOrEmpty()) return emptyList()
        val out = ArrayList<Long>()
        for (item in text.split(',')) {
            val value = item.trim()
            if (value.isEmpty()) continue
            out.add(parseDateValue(value, zone, allDay) ?: return null)
        }
        return out
    }

    fun formatDateList(values: List<Long>, allDay: Boolean): String? {
        if (values.isEmpty()) return null
        return values.sorted().joinToString(",") {
            if (allDay) formatUtcDate(it) else formatUtcDateTime(it)
        }
    }

    private fun parseDateValue(value: String, zone: ZoneId, allDay: Boolean): Long? {
        val text = value.trim()
        text.toLongOrNull()?.let { return it }
        val utc = text.endsWith("Z", ignoreCase = true)
        val core = if (utc) text.dropLast(1) else text
        val effectiveZone = when {
            utc -> ZoneOffset.UTC
            allDay -> ZoneOffset.UTC
            else -> zone
        }
        if (core.length == 8) {
            val date = runCatching { LocalDate.parse(core, DateTimeFormatter.BASIC_ISO_DATE) }
                .getOrNull() ?: return null
            return date.atStartOfDay(effectiveZone).toInstant().toEpochMilli()
        }
        if (core.length == 15 && core[8] == 'T') {
            val dateTime = runCatching { LocalDateTime.parse(core, basicDateTime) }
                .getOrNull() ?: return null
            return dateTime.atZone(effectiveZone).toInstant().toEpochMilli()
        }
        return null
    }
}