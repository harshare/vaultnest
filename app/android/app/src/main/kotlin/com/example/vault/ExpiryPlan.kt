package com.example.vault

import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject
import java.util.Calendar
import java.util.TimeZone

/** What the widget shows. The names must match `ExpiryWidget` in Dart. */
internal enum class WidgetMode { off, count, names }

/**
 * [name] is only there if the user wants names on the widget. Reminders up to
 * and including [checkedDay] were given.
 */
internal data class ExpiringDocument(val day: Long, val name: String?, val checkedDay: Long)

/** [count] documents expire [daysLeft] days from now. [day] is that day. */
internal data class Reminder(val day: Long, val daysLeft: Int, val count: Int)

/**
 * What reminders and the widget need while the vault is locked. [ExpiryFile]
 * keeps it encrypted. Days are counted from 1970-01-01 (see [localDay]).
 *
 * Only logic, and the time is always passed in: `ExpiryPlanTest` tests it.
 */
internal data class ExpiryPlan(
    /** How many days before to remind. Empty for no reminders. */
    val daysBefore: List<Int>,
    val widget: WidgetMode,
    val documents: List<ExpiringDocument>,
) {
    /**
     * Reminders to give [today], soonest first. That includes any that were
     * missed while the phone was off, unless the document has expired since.
     */
    fun due(today: Long): List<Reminder> = documents
        .filter {
            val new = (minOf(it.checkedDay, today) + 1)..today
            it.day >= today && daysBefore.any { days -> it.day - days in new }
        }
        .groupBy { it.day }
        .map { (day, documents) -> Reminder(day, (day - today).toInt(), documents.size) }
        .sortedBy { it.day }

    /** The plan once the reminders that are [due] were given. */
    fun checked(today: Long) = copy(documents = documents.map { it.copy(checkedDay = today) })

    /** Documents for the widget, soonest first. */
    fun soon(today: Long): List<ExpiringDocument> =
        documents.filter { it.day - today in 0..SOON_DAYS }.sortedBy { it.day }

    /**
     * When to look again, in milliseconds since 1970: the next 9 o'clock, or
     * at once if today's is over and a document wasn't there or was missed.
     */
    fun nextCheck(now: Long, zone: TimeZone): Long {
        val nine = Calendar.getInstance(zone).apply {
            timeInMillis = now
            set(Calendar.HOUR_OF_DAY, REMIND_HOUR)
            set(Calendar.MINUTE, 0)
            set(Calendar.SECOND, 0)
            set(Calendar.MILLISECOND, 0)
        }
        if (nine.timeInMillis > now) return nine.timeInMillis
        val today = localDay(now, zone)
        if (documents.any { it.checkedDay < today }) return now
        nine.add(Calendar.DAY_OF_MONTH, 1)
        return nine.timeInMillis
    }

    fun toJson(): String = JSONObject()
        .put("daysBefore", JSONArray(daysBefore))
        .put("widget", widget.name)
        .put(
            "documents",
            JSONArray(
                documents.map {
                    JSONObject()
                        .put("day", it.day)
                        .putOpt("name", it.name)
                        .put("checkedDay", it.checkedDay)
                },
            ),
        )
        .toString()

    companion object {
        /** As `kSoonDays` in Dart. */
        const val SOON_DAYS = 90
        const val REMIND_HOUR = 9

        /**
         * A plan with new settings or [documents], given as the day they
         * expire and their name. It goes on from [old], so no reminder is
         * given twice or lost.
         *
         * What is new since today's check can still be due today: a document,
         * a changed date, or a chosen day. Documents are told apart only by
         * the day they expire, since nothing else about them is kept.
         */
        fun make(
            daysBefore: List<Int>,
            widget: WidgetMode,
            documents: List<Pair<Long, String?>>,
            old: ExpiryPlan?,
            today: Long,
        ): ExpiryPlan {
            val known = old?.documents.orEmpty().groupBy { it.day }
                .mapValues { it.value.toMutableList() }
            return ExpiryPlan(
                daysBefore,
                widget,
                documents.map { (day, name) ->
                    val before = known[day]?.removeFirstOrNull()
                    val wasPlanned = before != null &&
                        old!!.daysBefore.any { it.toLong() == day - today }
                    val latest = if (wasPlanned) today else today - 1
                    ExpiringDocument(day, name, minOf(before?.checkedDay ?: latest, latest))
                },
            )
        }

        @Throws(JSONException::class)
        fun fromJson(json: String): ExpiryPlan {
            val root = JSONObject(json)
            val days = root.getJSONArray("daysBefore")
            val documents = root.getJSONArray("documents")
            return ExpiryPlan(
                List(days.length(), days::getInt),
                WidgetMode.entries.find { it.name == root.getString("widget") } ?: WidgetMode.off,
                List(documents.length()) {
                    val document = documents.getJSONObject(it)
                    ExpiringDocument(
                        document.getLong("day"),
                        if (document.has("name")) document.getString("name") else null,
                        document.getLong("checkedDay"),
                    )
                },
            )
        }

        /** The day it is in [zone], counted from 1970-01-01. */
        fun localDay(now: Long, zone: TimeZone): Long =
            Math.floorDiv(now + zone.getOffset(now), 24 * 60 * 60 * 1000L)
    }
}
