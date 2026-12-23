package com.example.vault

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.TimeZone

class CrashLogTest {
    @get:Rule val folder = TemporaryFolder()

    private val dir by lazy { File(folder.root, "crashes") }
    private val log by lazy { CrashLog(dir) }

    @Test
    fun keepsNothingUntilTurnedOn() {
        log.add("today", "Kotlin", "x")
        assertFalse(dir.exists())
        assertEquals(emptyList<String>(), log.reports())
    }

    @Test
    fun turningOffDeletesEverything() {
        log.set(on = true, now = 5)
        assertEquals(5, log.checkedUntil)
        log.add("today", "Kotlin", "x")
        assertEquals(listOf("today\nKotlin\nx"), log.reports())
        log.set(on = false)
        assertFalse(dir.exists())
    }

    @Test
    fun clearingKeepsItOn() {
        log.set(on = true, now = 5)
        log.add("today", "Kotlin", "x")
        log.clear()
        assertEquals(emptyList<String>(), log.reports())
        assertTrue(log.isOn)
        assertEquals(5, log.checkedUntil)
    }

    @Test
    fun keepsTheLatestOnceEach() {
        log.set(on = true)
        for (i in 1..CrashLog.MAX_REPORTS + 3) repeat(2) { log.add("today", "Kotlin", "$i") }
        assertEquals(
            (4..CrashLog.MAX_REPORTS + 3).map { "today\nKotlin\n$it" },
            log.reports(),
        )
        log.add("today", "Kotlin", "y".repeat(100_000))
        assertEquals(CrashLog.MAX_LENGTH, log.reports().last().length)
    }

    @Test
    fun saysNothingThatAnErrorSaid() {
        val error = IllegalStateException(
            "passport.pdf",
            RuntimeException("Erika Mustermann").apply { addSuppressed(Exception("secret")) },
        )
        val stripped = Crash.of(error)
        for (text in listOf(Crash.describe(error), stripped.stackTraceToString())) {
            assertTrue(text.contains("java.lang.IllegalStateException"))
            assertTrue(text.contains("java.lang.RuntimeException"))
            assertTrue(text.contains("CrashLogTest"))
            for (secret in listOf("passport", "Erika", "secret")) assertFalse(text.contains(secret))
        }
        assertEquals(error.stackTrace.toList(), stripped.stackTrace.toList())
    }

    @Test
    fun endsForErrorsThatCauseEachOther() {
        val a = Exception("a")
        a.initCause(Exception("b", a))
        assertTrue(Crash.describe(a).isNotEmpty())
    }

    @Test
    fun givesTheDayButNotTheTime() {
        assertEquals(
            "2026-12-23, version 1.2.3 (4), Android API 36",
            CrashLog.heading("1.2.3", 4, 36, 1_798_009_200_000, TimeZone.getTimeZone("UTC")),
        )
    }

    @Test
    fun placesAPanic() {
        assertEquals("e40c292c:218", CrashLog.place((0xe40c292cL shl 32) or 218))
        assertEquals("0000000a:1", CrashLog.place((10L shl 32) or 1))
    }
}
