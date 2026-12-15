package com.psyche.kelivo

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Calendar

class AlarmRequestTest {
    private fun success(
        hour: Any?,
        minute: Any?,
        days: Any? = null,
        label: Any? = null,
        vibrate: Any? = null,
    ): AlarmRequest {
        val result = AlarmRequestParser.parse(hour, minute, days, label, vibrate)
        assertTrue("expected success, got $result", result is AlarmParseResult.Success)
        return (result as AlarmParseResult.Success).request
    }

    private fun failure(
        hour: Any?,
        minute: Any?,
        days: Any? = null,
        label: Any? = null,
        vibrate: Any? = null,
    ): AlarmParseResult.Failure {
        val result = AlarmRequestParser.parse(hour, minute, days, label, vibrate)
        assertTrue("expected failure, got $result", result is AlarmParseResult.Failure)
        return result as AlarmParseResult.Failure
    }

    @Test
    fun oneTimeRequest() {
        val request = success(7, 30)
        assertEquals(7, request.hour)
        assertEquals(30, request.minute)
        assertTrue(request.days.isEmpty())
        assertEquals(false, request.repeats)
        assertNull(request.label)
        assertNull(request.vibrate)
    }

    @Test
    fun numericStringsAreAccepted() {
        val request = success("07", "05")
        assertEquals(7, request.hour)
        assertEquals(5, request.minute)
    }

    @Test
    fun weeklyDaysAreDedupedAndSorted() {
        val request = success(7, 0, listOf("wed", "MON", "monday"), null, true)
        assertEquals(listOf(Calendar.MONDAY, Calendar.WEDNESDAY), request.days)
        assertEquals(true, request.repeats)
        assertEquals(true, request.vibrate)
    }

    @Test
    fun emptyDaysIsOneTime() {
        val request = success(7, 0, emptyList<String>())
        assertTrue(request.days.isEmpty())
        assertEquals(false, request.repeats)
    }

    @Test
    fun invalidHour() {
        assertEquals("INVALID_ARGS", failure(24, 0).code)
        assertEquals("INVALID_ARGS", failure(-1, 0).code)
        assertEquals("INVALID_ARGS", failure(7.5, 0).code)
    }

    @Test
    fun invalidMinute() {
        assertEquals("INVALID_ARGS", failure(7, 60).code)
    }

    @Test
    fun missingRequired() {
        assertEquals("MISSING_REQUIRED", failure(null, 0).code)
        assertEquals("MISSING_REQUIRED", failure(7, null).code)
    }

    @Test
    fun unknownDayIsRejected() {
        assertEquals("INVALID_ARGS", failure(7, 0, listOf("funday")).code)
    }

    @Test
    fun daysWrongTypeIsRejected() {
        assertEquals("INVALID_ARGS", failure(7, 0, "mon").code)
        assertEquals("INVALID_ARGS", failure(7, 0, listOf(1)).code)
    }

    @Test
    fun labelIsNormalizedAndLimited() {
        assertEquals("Wake up", success(7, 0, null, "  Wake\nup  ").label)
        assertNull(success(7, 0, null, "   ").label)
        assertEquals(
            "INVALID_ARGS",
            failure(7, 0, null, "x".repeat(101)).code,
        )
    }

    @Test
    fun vibrateParsing() {
        assertNull(success(7, 0, null, null, null).vibrate)
        assertEquals(true, success(7, 0, null, null, true).vibrate)
        assertEquals(false, success(7, 0, null, null, "false").vibrate)
        assertEquals("INVALID_ARGS", failure(7, 0, null, null, "yes").code)
    }

    @Test
    fun calendarDayNamesRoundTrip() {
        val pairs = listOf(
            "mon" to Calendar.MONDAY,
            "tue" to Calendar.TUESDAY,
            "wed" to Calendar.WEDNESDAY,
            "thu" to Calendar.THURSDAY,
            "fri" to Calendar.FRIDAY,
            "sat" to Calendar.SATURDAY,
            "sun" to Calendar.SUNDAY,
        )
        for ((name, value) in pairs) {
            assertEquals(value, AlarmRequestParser.dayToCalendar(name))
            assertEquals(name, AlarmRequestParser.calendarDayToName(value))
        }
    }

    @Test
    fun formatsTime() {
        assertEquals("07:05", AlarmRequestParser.formatTime(7, 5))
        assertEquals("23:59", AlarmRequestParser.formatTime(23, 59))
    }
}