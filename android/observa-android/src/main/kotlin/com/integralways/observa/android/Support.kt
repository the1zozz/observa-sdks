package com.integralways.observa.android

import org.json.JSONArray
import org.json.JSONObject
import java.io.PrintWriter
import java.io.StringWriter
import java.net.URLDecoder
import java.security.MessageDigest
import java.util.UUID

internal const val MAX_MESSAGE = 1_000
internal const val MAX_STACK = 16 * 1024
private const val MAX_TAG_LENGTH = 100
private const val MAX_DEPTH = 20

/**
 * The app's data as JSON: maps, lists, arrays, strings, numbers, booleans and null as themselves; anything else by its
 * `toString()`, so an object the SDK doesn't know never breaks a call. NaN and infinity, which JSON can't hold, become
 * text.
 */
internal fun toJson(value: Any?, depth: Int = 0): Any = when {
    value == null -> JSONObject.NULL
    depth > MAX_DEPTH -> value.toString()
    value is String || value is Boolean || value is Int || value is Long || value is Short || value is Byte -> value
    value is Double -> if (value.isNaN() || value.isInfinite()) value.toString() else value
    value is Float -> if (value.isNaN() || value.isInfinite()) value.toString() else value.toDouble()
    value is Number -> value
    value is Map<*, *> -> JSONObject().also { json ->
        value.forEach { (k, v) -> if (k != null) json.put(k.toString(), toJson(v, depth + 1)) }
    }
    value is Iterable<*> -> JSONArray().also { json -> value.forEach { json.put(toJson(it, depth + 1)) } }
    value is Array<*> -> JSONArray().also { json -> value.forEach { json.put(toJson(it, depth + 1)) } }
    value is JSONObject || value is JSONArray -> value
    else -> value.toString()
}

internal fun jsonObject(map: Map<String, Any?>): JSONObject = toJson(map) as JSONObject

internal fun utf8Length(text: String): Int = text.toByteArray(Charsets.UTF_8).size

internal fun uuid(): String = UUID.randomUUID().toString()

/** Text cut to `max` characters, never in the middle of a surrogate pair. */
internal fun truncate(text: String?, max: Int): String? {
    if (text == null || text.length <= max) return text
    var end = max - 1
    if (Character.isHighSurrogate(text[end - 1])) end--
    return text.substring(0, end) + "…"
}

/** An exception as Observa's `$error` reads it: its class, message, stack trace (with causes) and fingerprint. */
internal class ErrorDescription(val kind: String, val message: String?, val stack: String?, val fingerprint: String)

internal fun describe(error: Throwable): ErrorDescription {
    val out = StringWriter()
    try {
        error.printStackTrace(PrintWriter(out))
    } catch (e: RuntimeException) {
        out.write(error.javaClass.name)
    }
    val kind = error.javaClass.name
    return ErrorDescription(
        kind, truncate(error.message, MAX_MESSAGE), truncate(out.toString(), MAX_STACK), fingerprint(kind, topFrames(error)),
    )
}

/** The class and method of the top five frames, without files and line numbers: they change with every build. */
internal fun topFrames(error: Throwable): String = buildString {
    error.stackTrace.take(5).forEach { append(it.className).append('.').append(it.methodName).append('\n') }
}

/** The same for the same failure at the same place, and the same as the Java SDK's: 16 hex characters. */
internal fun fingerprint(kind: String, where: String): String {
    val hash = MessageDigest.getInstance("SHA-256").digest("$kind\n$where".toByteArray(Charsets.UTF_8))
    return (0 until 8).joinToString("") { "%02x".format(hash[it]) }
}

private val UTM = linkedMapOf(
    "utm_source" to "source", "utm_medium" to "medium", "utm_campaign" to "name", "utm_term" to "term",
    "utm_content" to "content",
)

/** The campaign tags of a link that opened the app (`myapp://offer?utm_source=newsletter`, or an app link). */
internal fun campaignOf(url: String?): Map<String, String>? {
    val query = url?.substringBefore('#')?.split('?', limit = 2)?.getOrNull(1) ?: return null
    val params = HashMap<String, String>()
    for (part in query.split('&')) {
        val name = part.substringBefore('=')
        val value = if ('=' in part) part.substringAfter('=') else ""
        try {
            params[URLDecoder.decode(name, "UTF-8")] = URLDecoder.decode(value, "UTF-8")
        } catch (e: IllegalArgumentException) {
            // a malformed tag is ignored
        }
    }
    val campaign = LinkedHashMap<String, String>()
    for ((param, field) in UTM) {
        val value = params[param]?.trim()
        if (!value.isNullOrEmpty()) campaign[field] = value.take(MAX_TAG_LENGTH)
    }
    if (campaign["source"] == null && params.containsKey("gclid")) {
        campaign["source"] = "google"
        if (campaign["medium"] == null) campaign["medium"] = "cpc"
    }
    return campaign.ifEmpty { null }
}

/** 1 s doubling to 60 s, plus up to 20 % random jitter (contract §6). */
internal fun backoff(attempt: Int): Long {
    val base = minOf(60_000L, 1_000L shl minOf(20, attempt - 1).coerceAtLeast(0))
    return base + (Math.random() * base * 0.2).toLong()
}

internal fun isRetryable(status: Int): Boolean = status == 0 || status == 408 || status == 429 || status >= 500
