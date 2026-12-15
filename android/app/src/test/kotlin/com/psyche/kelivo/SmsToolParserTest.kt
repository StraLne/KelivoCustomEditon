package com.psyche.kelivo

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SmsToolParserTest {
    @Test
    fun parsesSingleRecipientString() {
        val result = SmsToolParser.parseSend("10086", "Hello")
        assertTrue(result is SmsParseResult.Success)
        val request = (result as SmsParseResult.Success).request
        assertEquals(listOf("10086"), request.recipients)
        assertEquals("Hello", request.body)
    }

    @Test
    fun parsesAndDedupesRecipients() {
        assertEquals(
            listOf("10086", "10010"),
            SmsToolParser.parseRecipients(
                listOf(" 10086 ", "10086", "", "10010"),
            ),
        )
    }

    @Test
    fun rejectsEmptyOrTooManyRecipients() {
        assertNull(SmsToolParser.parseRecipients(emptyList<String>()))
        assertNull(SmsToolParser.parseRecipients("   "))
        assertNull(SmsToolParser.parseRecipients((1..11).map { it.toString() }))
    }

    @Test
    fun validatesBody() {
        assertNull(SmsToolParser.parseBody(null))
        assertNull(SmsToolParser.parseBody("   "))
        assertNull(SmsToolParser.parseBody("x".repeat(5001)))
        assertEquals("x".repeat(5000), SmsToolParser.parseBody("x".repeat(5000)))
    }

    @Test
    fun missingSendFieldsFail() {
        val result = SmsToolParser.parseSend(null, null)
        assertTrue(result is SmsParseResult.Failure)
        assertEquals("INVALID_ARGS", (result as SmsParseResult.Failure).code)
    }

    @Test
    fun clampsReadLimit() {
        assertEquals(20, SmsToolParser.parseReadLimit(null))
        assertEquals(1, SmsToolParser.parseReadLimit(0))
        assertEquals(50, SmsToolParser.parseReadLimit(100))
        assertEquals(7, SmsToolParser.parseReadLimit("7"))
    }
}