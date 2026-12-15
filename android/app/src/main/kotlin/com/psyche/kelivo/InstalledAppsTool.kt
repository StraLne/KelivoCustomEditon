package com.psyche.kelivo

import android.content.Context
import android.content.pm.ApplicationInfo
import android.os.Build
import org.json.JSONArray
import org.json.JSONObject

internal object InstalledAppsTool {
    fun list(context: Context, argsJson: String): String {
        val params = JSONObject(argsJson)
        val query = params.optString("query").trim()
            .takeIf { it.isNotEmpty() }
            ?.lowercase()
        val limit = (params.optString("limit").toIntOrNull()
            ?: params.optInt("limit", 300)).coerceIn(1, 1000)
        val includeSystem = if (params.has("include_system")) {
            params.optBoolean("include_system", true)
        } else {
            true
        }

        val pm = context.packageManager
        val apps = pm.getInstalledPackages(0).asSequence().mapNotNull { info ->
            val application = info.applicationInfo ?: return@mapNotNull null
            val system = (application.flags and ApplicationInfo.FLAG_SYSTEM) != 0
            if (!includeSystem && system) return@mapNotNull null
            val label = runCatching {
                pm.getApplicationLabel(application).toString()
            }.getOrDefault(info.packageName)
            if (query != null &&
                !info.packageName.lowercase().contains(query) &&
                !label.lowercase().contains(query)
            ) {
                return@mapNotNull null
            }
            val versionCode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                info.longVersionCode
            } else {
                @Suppress("DEPRECATION")
                info.versionCode.toLong()
            }
            InstalledApp(
                packageName = info.packageName,
                label = label,
                versionName = info.versionName ?: "",
                versionCode = versionCode,
                system = system,
            )
        }.sortedBy { it.label.lowercase() }.toList()

        val shown = apps.take(limit)
        val array = JSONArray()
        for (app in shown) {
            array.put(
                JSONObject()
                    .put("package", app.packageName)
                    .put("label", app.label)
                    .put("version_name", app.versionName)
                    .put("version_code", app.versionCode)
                    .put("system", app.system),
            )
        }
        return JSONObject()
            .put("total", apps.size)
            .put("count", shown.size)
            .put("truncated", apps.size > shown.size)
            .put("apps", array)
            .toString()
    }
}

private data class InstalledApp(
    val packageName: String,
    val label: String,
    val versionName: String,
    val versionCode: Long,
    val system: Boolean,
)