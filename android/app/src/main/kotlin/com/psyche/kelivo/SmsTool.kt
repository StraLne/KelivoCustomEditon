package com.psyche.kelivo

internal data class SmsSendRequest(
    val recipients: List<String>,
    val body: String,
)

internal sealed interface SmsParseResult {
    data class Success(val request: SmsSendRequest) : SmsParseResult

    data class Failure(val code: String, val message: String) : SmsParseResult
}

internal object SmsToolParser {
    const val MAX_RECIPIENTS = 10
    const val MAX_BODY_LENGTH = 5000
    const val DEFAULT_READ_LIMIT = 20
    const val MAX_READ_LIMIT = 50

    fun parseSend(to: Any?, body: Any?): SmsParseResult {
        val recipients = parseRecipients(to) ?: return SmsParseResult.Failure(
            "INVALID_ARGS",
            "'to' must contain 1-$MAX_RECIPIENTS phone numbers.",
        )
        val message = parseBody(body) ?: return SmsParseResult.Failure(
            "INVALID_ARGS",
            "'body' must be a non-empty string up to $MAX_BODY_LENGTH characters.",
        )
        return SmsParseResult.Success(SmsSendRequest(recipients, message))
    }

    fun parseRecipients(raw: Any?): List<String>? {
        val values: List<*> = when (raw) {
            null -> return null
            is String -> listOf(raw)
            is List<*> -> raw
            is Array<*> -> raw.toList()
            is Iterable<*> -> raw.toList()
            else -> return null
        }
        val recipients = LinkedHashSet<String>()
        for (item in values) {
            if (item !is String) return null
            val value = item.trim()
            if (value.isEmpty()) continue
            recipients.add(value)
            if (recipients.size > MAX_RECIPIENTS) return null
        }
        return recipients.takeIf { it.isNotEmpty() }?.toList()
    }

    fun parseBody(raw: Any?): String? {
        if (raw !is String) return null
        if (raw.isEmpty() || raw.isBlank()) return null
        if (raw.length > MAX_BODY_LENGTH) return null
        return raw
    }

    fun parseReadLimit(raw: Any?): Int {
        val value = when (raw) {
            is Int -> raw
            is Long -> raw.toInt()
            is Double -> if (raw % 1.0 == 0.0) raw.toInt() else null
            is String -> raw.trim().toIntOrNull()
            else -> null
        }
        return (value ?: DEFAULT_READ_LIMIT).coerceIn(1, MAX_READ_LIMIT)
    }
}