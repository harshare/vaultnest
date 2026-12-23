package com.example.vault

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.text.SimpleDateFormat
import java.util.TimeZone
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey

/** Reminders on a made-up clock. */
class ExpiryPlanTest {
    private val berlin = TimeZone.getTimeZone("Europe/Berlin")

    private fun at(time: String, zone: TimeZone = berlin): Long =
        SimpleDateFormat("yyyy-MM-dd HH:mm").apply { timeZone = zone }.parse(time)!!.time

    private fun day(date: String) = ExpiryPlan.localDay(at("$date 12:00"), berlin)

    private fun plan(
        vararg days: String,
        checked: String = "2026-01-01",
        daysBefore: List<Int> = listOf(90, 30, 7, 0),
    ) = ExpiryPlan(
        daysBefore,
        WidgetMode.count,
        days.map { ExpiringDocument(day(it), null, day(checked)) },
    )

    /** The same documents and settings again, or other ones, on [today]. */
    private fun ExpiryPlan?.changed(
        today: Long,
        days: List<Long> = this!!.documents.map { it.day },
        daysBefore: List<Int> = this?.daysBefore ?: listOf(90, 30, 7, 0),
    ) = ExpiryPlan.make(daysBefore, WidgetMode.count, days.map { it to null }, this, today)

    /** Plays [ExpiryWorker] on each of [days]; returns what it said when. */
    private fun run(start: ExpiryPlan, days: LongRange, off: LongRange = LongRange.EMPTY): List<Pair<Long, Reminder>> {
        var plan = start
        val said = mutableListOf<Pair<Long, Reminder>>()
        for (today in days) {
            if (today in off) continue
            plan.due(today).forEach { said += today to it }
            plan = plan.checked(today)
        }
        return said
    }

    @Test
    fun remindsOnEachChosenDayOnce() {
        val expiry = day("2026-12-31")
        val said = run(plan("2026-12-31"), day("2026-01-02")..day("2027-02-01"))
        assertEquals(listOf(90, 30, 7, 0), said.map { it.second.daysLeft })
        assertEquals(listOf(90L, 30L, 7L, 0L), said.map { expiry - it.first })
    }

    @Test
    fun remindsOnlyOnTheDaysTheUserChose() {
        val start = plan("2026-12-31", daysBefore = listOf(14, 1))
        val said = run(start, day("2026-01-02")..day("2027-02-01"))
        assertEquals(listOf(14, 1), said.map { it.second.daysLeft })
        val none = plan("2026-12-31", daysBefore = emptyList())
        assertTrue(run(none, day("2026-01-02")..day("2027-02-01")).isEmpty())
    }

    @Test
    fun catchesUpAfterThePhoneWasOff() {
        // Off from 32 to 21 days before: one reminder, with the days that are left.
        val expiry = day("2026-12-31")
        val said = run(
            plan("2026-12-31", checked = "2026-10-31"),
            (expiry - 60)..(expiry - 10),
            off = (expiry - 32)..(expiry - 21),
        )
        assertEquals(listOf(20), said.map { it.second.daysLeft })
        // Two missed at once are one reminder.
        assertEquals(1, plan("2026-12-31", checked = "2026-11-01").due(expiry - 5).size)
        // Expired meanwhile: nothing.
        assertTrue(plan("2026-12-31", checked = "2026-11-01").due(expiry + 1).isEmpty())
    }

    @Test
    fun documentsOfOneDayAreOneReminder() {
        val start = plan("2026-06-30", "2026-06-07", "2026-06-30", checked = "2026-05-30")
        assertEquals(
            listOf(
                Reminder(day("2026-06-07"), 7, 1),
                Reminder(day("2026-06-30"), 30, 2),
            ),
            start.due(day("2026-05-31")),
        )
    }

    @Test
    fun aChangedPlanGoesOnWhereTheOldOneWas() {
        val today = day("2026-12-01")
        val old = plan("2026-12-31", checked = "2026-12-01")
        assertTrue("given today already", old.changed(today).due(today).isEmpty())
        val none: ExpiryPlan? = null
        val expiry = listOf(day("2026-12-31"))
        assertEquals("the first plan starts today", 1, none.changed(today, expiry).due(today).size)
        // A date from long ago doesn't bring up everything since.
        assertTrue(none.changed(today, expiry, listOf(90)).due(today).isEmpty())
        // Missed days stay due.
        val late = plan("2026-12-31", checked = "2026-11-28").changed(today + 2)
        assertEquals(28, late.due(today + 2).single().daysLeft)
    }

    @Test
    fun aDocumentAddedAfterTodaysCheckIsStillDueToday() {
        val today = day("2026-12-01")
        val now = at("2026-12-01 15:00")
        val inThirty = day("2026-12-31")
        val old = plan("2026-12-31", "2026-12-08", checked = "2026-12-01")
        assertTrue(old.nextCheck(now, berlin) > now)

        // Another one for a day that was reminded of, and one for another day.
        val added = old.changed(today, listOf(inThirty, today + 7, inThirty, today + 90))
        assertEquals("looks at once", now, added.nextCheck(now, berlin))
        assertEquals(
            listOf(Reminder(inThirty, 30, 1), Reminder(today + 90, 90, 1)),
            added.due(today),
        )
        // Still so after another change before that look, and never twice.
        assertEquals(added.due(today), added.changed(today).due(today))
        val given = added.checked(today)
        assertTrue(given.due(today).isEmpty())
        assertTrue(given.changed(today).due(today).isEmpty())
        assertEquals(at("2026-12-02 09:00"), given.nextCheck(now, berlin))
        assertTrue(run(given, today + 1..today + 5).isEmpty())
    }

    @Test
    fun aDateOrDayChangedAfterTodaysCheckIsStillDueToday() {
        val today = day("2026-12-01")
        val old = plan("2027-06-30", "2026-12-15", checked = "2026-12-01")
        val moved = old.changed(today, listOf(today + 7, today + 14))
        assertEquals(listOf(Reminder(today + 7, 7, 1)), moved.due(today))
        // The user adds "14 days before".
        val more = moved.checked(today).changed(today, daysBefore = listOf(14, 7))
        assertEquals(listOf(Reminder(today + 14, 14, 1)), more.due(today))
        // Reminders turned on while only the widget was.
        val widget = plan("2026-12-08", checked = "2026-12-01", daysBefore = emptyList())
        assertEquals(1, widget.changed(today, daysBefore = listOf(7)).due(today).size)
    }

    @Test
    fun aClockThatWasInTheFutureDoesNotStopReminders() {
        val today = day("2026-12-01")
        val old = plan("2026-12-31", checked = "2030-01-01")
        assertTrue(old.due(today).isEmpty())
        val next = old.changed(today)
        assertEquals(listOf(7, 0), run(next, today..today + 40).map { it.second.daysLeft })
    }

    @Test
    fun theWidgetCountsTheNext90Days() {
        val today = day("2026-06-01")
        val start = plan("2026-05-31", "2026-08-30", "2026-06-01", "2026-08-31")
        assertEquals(listOf(today, today + 90), start.soon(today).map { it.day })
        assertEquals(2, start.soon(today + 1).size)
    }

    @Test
    fun looksEveryMorningAtNine() {
        val today = plan("2027-01-01", checked = "2026-03-10")
        val yesterday = plan("2027-01-01", checked = "2026-03-09")
        assertEquals(at("2026-03-10 09:00"), yesterday.nextCheck(at("2026-03-10 08:59"), berlin))
        assertEquals(at("2026-03-11 09:00"), today.nextCheck(at("2026-03-10 09:00"), berlin))
        assertEquals(at("2026-03-11 09:00"), today.nextCheck(at("2026-03-10 23:59"), berlin))
        // Missed, such as when the app is opened before Android ran it.
        val now = at("2026-03-10 09:20")
        assertEquals(now, yesterday.nextCheck(now, berlin))
        // The night the clocks change.
        val before = plan("2027-01-01", checked = "2026-03-28")
        assertEquals(at("2026-03-29 09:00"), before.nextCheck(at("2026-03-28 10:00"), berlin))
        // Another time zone.
        val tokyo = TimeZone.getTimeZone("Asia/Tokyo")
        assertEquals(at("2026-03-11 09:00", tokyo), today.nextCheck(at("2026-03-10 23:00"), tokyo))
    }

    @Test
    fun theDayIsTheOneOnTheWall() {
        val la = TimeZone.getTimeZone("America/Los_Angeles")
        assertEquals(0, ExpiryPlan.localDay(0, TimeZone.getTimeZone("UTC")))
        assertEquals(-1, ExpiryPlan.localDay(0, la))
        assertEquals(
            ExpiryPlan.localDay(at("2026-07-01 00:01"), berlin) - 1,
            ExpiryPlan.localDay(at("2026-07-01 00:01"), la),
        )
    }
}

class ExpiryFileTest {
    @get:Rule val folder = TemporaryFolder()

    private class MemoryKey : ExpiryKey {
        var key: SecretKey? = null

        override fun get() = key

        override fun create() = KeyGenerator.getInstance("AES").apply { init(256) }
            .generateKey().also { key = it }

        override fun delete() {
            key = null
        }
    }

    private val key = MemoryKey()
    private val path by lazy { File(folder.root, "expiry.v1") }
    private val file by lazy { ExpiryFile(path, key) }
    private val plan = ExpiryPlan(
        listOf(30, 0),
        WidgetMode.names,
        listOf(
            ExpiringDocument(20_000, "Pässport", checkedDay = 19_000),
            ExpiringDocument(20_001, null, checkedDay = 19_001),
        ),
    )

    @Test
    fun roundTrip() {
        assertFalse(file.exists())
        assertNull(file.read())
        file.write(plan)
        assertEquals(plan, file.read())
        file.write(plan.checked(19_002))
        assertEquals(plan.checked(19_002), file.read())
        assertEquals("no temporary file", listOf(path), folder.root.listFiles()!!.toList())
    }

    @Test
    fun nothingReadableAndTheSameSizeForAFewDocuments() {
        file.write(plan)
        val bytes = path.readBytes()
        for (word in listOf("Pässport", "documents", "20000")) {
            assertFalse(String(bytes, Charsets.ISO_8859_1).contains(String(word.toByteArray(), Charsets.ISO_8859_1)))
        }
        file.write(plan.copy(documents = emptyList()))
        assertEquals(bytes.size, path.readBytes().size)
        assertFalse("a new nonce each time", bytes.contentEquals(path.readBytes()))
    }

    @Test
    fun damagedOrForeignFilesAreNotRead() {
        file.write(plan)
        val good = path.readBytes()
        for (i in good.indices step 7) {
            path.writeBytes(good.copyOf().also { it[i] = (it[i].toInt() xor 1).toByte() })
            assertNull("byte $i", file.read())
        }
        for (size in listOf(0, 1, 2, 13, 14, 20, good.size - 1)) {
            path.writeBytes(good.copyOf(size))
            assertNull("size $size", file.read())
        }
        path.writeBytes(good)
        assertEquals(plan, file.read())
        key.create()
        assertNull("another key", file.read())
    }

    @Test
    fun deletingAlsoDeletesTheKey() {
        file.write(plan)
        file.delete()
        assertFalse(file.exists())
        assertNull(key.key)
    }
}
