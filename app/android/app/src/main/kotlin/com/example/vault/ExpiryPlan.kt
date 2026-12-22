package com.example.vault

import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject
import java.util.Calendar
import java.util.TimeZone

/** What the widget shows. The names must match `ExpiryWidget` in Dart. */
internal enum class WidgetMode { off, count, names }

/** [name] is only there if the user wants names on the widget. */
internal data class ExpiringDocument(val day: Long, val name: String?)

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
    /** Reminders up to and including this day were given. */
    val checkedDay: Long,
) {
    /**
     * Reminders to give [today], soonest first. That includes any that were
     * missed while the phone was off, unless the document has expired since.
     */
    fun due(today: Long): List<Reminder> {
        val new = (minOf(checkedDay, today) + 1)..today
        return documents
            .filter { it.day >= today && daysBefore.any { days -> it.day - days in new } }
            .groupBy { it.day }
            .map { (day, documents) -> Reminder(day, (day - today).toInt(), documents.size) }
            .sortedBy { it.day }
    }

    /** Documents for the widget, soonest first. */
    fun soon(today: Long): List<ExpiringDocument> =
        documents.filter { it.day - today in 0..SOON_DAYS }.sortedBy { it.day }

    /**
     * When to look again, in milliseconds since 1970: the next 9 o'clock, or
     * at once if today's is over and was missed.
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
        if (checkedDay < localDay(now, zone)) return now
        nine.add(Calendar.DAY_OF_MONTH, 1)
        return nine.timeInMillis
    }

    fun toJson(): String = JSONObject()
        .put("daysBefore", JSONArray(daysBefore))
        .put("widget", widget.name)
        .put("checkedDay", checkedDay)
        .put(
            "documents",
            JSONArray(
                documents.map { JSONObject().put("day", it.day).putOpt("name", it.name) },
            ),
        )
        .toString()

    companion object {
        /** As `kSoonDays` in Dart. */
        const val SOON_DAYS = 90
        const val REMIND_HOUR = 9

        /**
         * A plan with new settings or documents. It goes on from [old], so no
         * reminder is given twice or lost.
         */
        fun make(
            daysBefore: List<Int>,
            widget: WidgetMode,
            documents: List<ExpiringDocument>,
            old: ExpiryPlan?,
            today: Long,
        ) = ExpiryPlan(
            daysBefore,
            widget,
            documents,
            checkedDay = minOf(old?.checkedDay ?: (today - 1), today),
        )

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
                    )
                },
                root.getLong("checkedDay"),
            )
        }

        /** The day it is in [zone], counted from 1970-01-01. */
        fun localDay(now: Long, zone: TimeZone): Long =
            Math.floorDiv(now + zone.getOffset(now), 24 * 60 * 60 * 1000L)
    }
}
