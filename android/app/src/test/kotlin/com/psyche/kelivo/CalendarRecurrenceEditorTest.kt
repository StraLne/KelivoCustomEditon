package com.psyche.kelivo

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.time.ZoneId
import java.time.ZonedDateTime

class CalendarRecurrenceEditorTest {
    private val zone: ZoneId = ZoneId.of("Asia/Shanghai")
    private val targetMillis: Long = ZonedDateTime
        .of(2026, 1, 19, 9, 0, 0, 0, zone)
        .toInstant()
        .toEpochMilli()

    @Test
    fun headRuleTruncatesCount() {
        assertEquals(
            "FREQ=WEEKLY;BYDAY=MO;COUNT=3",
            CalendarRecurrenceEditor.headRule(
                "FREQ=WEEKLY;BYDAY=MO;COUNT=10",
                targetMillis,
                3,
            ),
        )
    }

    @Test
    fun headRuleReturnsNullWhenNothingComesBefore() {
        assertNull(
            CalendarRecurrenceEditor.headRule(
                "FREQ=WEEKLY;BYDAY=MO;COUNT=3",
                targetMillis,
                0,
            ),
        )
    }

    @Test
    fun headRuleAddsUntilToAnUnboundedRule() {
        assertEquals(
            "FREQ=WEEKLY;BYDAY=MO;UNTIL=20260119T005959Z",
            CalendarRecurrenceEditor.headRule(
                "FREQ=WEEKLY;BYDAY=MO",
                targetMillis,
                null,
            ),
        )
    }

    @Test
    fun tailRuleKeepsTheRemainingCount() {
        assertEquals(
            "FREQ=WEEKLY;BYDAY=MO;COUNT=6",
            CalendarRecurrenceEditor.tailRule(
                "FREQ=WEEKLY;BYDAY=MO;COUNT=10",
                3,
                10,
            ),
        )
    }

    @Test
    fun tailRuleReturnsNullWhenCountIsExhausted() {
        assertNull(
            CalendarRecurrenceEditor.tailRule(
                "FREQ=WEEKLY;BYDAY=MO;COUNT=4",
                3,
                4,
            ),
        )
    }

    @Test
    fun tailRuleKeepsUntil() {
        assertEquals(
            "FREQ=WEEKLY;BYDAY=MO;UNTIL=20261231T155959Z",
            CalendarRecurrenceEditor.tailRule(
                "FREQ=WEEKLY;BYDAY=MO;UNTIL=20261231T155959Z",
                3,
                null,
            ),
        )
    }

    @Test
    fun parsesAndFormatsRfc5545Durations() {
        assertEquals(5_400_000L, CalendarRecurrenceEditor.parseDurationMillis("PT1H30M"))
        assertEquals(86_400_000L, CalendarRecurrenceEditor.parseDurationMillis("P1D"))
        assertEquals("P0DT1H0M0S", CalendarRecurrenceEditor.durationString(3_600_000L, false))
        assertEquals("P1D", CalendarRecurrenceEditor.durationString(86_400_000L, true))
    }

    @Test
    fun parsesAndFormatsDateLists() {
        val parsed = CalendarRecurrenceEditor.parseDateList(
            "20260105T010000Z,20260112T010000Z",
            zone,
            false,
        )
        requireNotNull(parsed)
        assertEquals(2, parsed.size)
        assertEquals(
            "20260105T010000Z,20260112T010000Z",
            CalendarRecurrenceEditor.formatDateList(parsed, false),
        )
    }

    @Test
    fun unknownDurationIsRejected() {
        assertNull(CalendarRecurrenceEditor.parseDurationMillis("tomorrow"))
    }
}