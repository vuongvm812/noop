package com.noop.data

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * The coverage gate for `.noopbak`: every database table travels because the file is copied whole, and
 * every SharedPreferences key the app sources use is either carried in `settings.json` or listed, with a
 * reason, in `backup_key_exclusions.json`. A new key in neither fails here. Swift twin:
 * `BackupKeyRegistryTests`.
 */
class BackupKeyRegistryTest {

    private val sourceRoot = File("src/main/java")

    private val exclusions = JSONObject(
        javaClass.classLoader!!.getResourceAsStream("backup_key_exclusions.json")!!.bufferedReader().readText(),
    )

    private fun strings(array: org.json.JSONArray) = (0 until array.length()).map { array.getString(it) }

    @Test fun everyPreferenceKeyIsBackedUpOrExcluded() {
        val (keys, computed) = scan()
        val excluded = exclusions.getJSONObject("excluded").let { groups ->
            groups.keys().asSequence().flatMap { strings(groups.getJSONArray(it)) }.toSet()
        }
        val sites = strings(exclusions.getJSONObject("computedKeys").getJSONArray("sites")).toSet()
        val backedUp = BackupSettingsBridge.PREFS.map { it.key }.toSet() + BackupSettingsBridge.BRIDGED_KEYS

        assertTrue("the scan found too little: it is broken, not the app", keys.size > 200)
        assertEquals(
            "add each to the whitelist (both platforms) or to backup_key_exclusions.json",
            emptyList<String>(), (keys - backedUp - excluded).sorted(),
        )
        assertEquals("review each run-time key, then add the site", emptyList<String>(), (computed - sites).sorted())
        assertEquals("a key cannot be both carried and excluded", emptyList<String>(), backedUp.intersect(excluded).sorted())
    }

    /** Literal keys, and "File.kt: expression" for keys built at run time. */
    private fun scan(): Pair<Set<String>, Set<String>> {
        val declaration = Regex("""\b(?:const\s+)?val\s+(\w+)\s*(?::\s*String)?\s*=\s*"([^"$\\\n]*)"""")
        val constant = Regex("""const\s+val\s+(\w+)\s*(?::\s*String)?\s*=\s*"([^"$\n]*)"""")
        val typeName = Regex("""\b(?:object|class|interface)\s+(\w+)""")
        val key = """("[^"\n]*"|[A-Za-z_][\w.]*(?:\([^()\n]*\))?)"""
        val uses = listOf(
            Regex("""\.get(?:Boolean|String|Int|Long|Float|StringSet)\(\s*$key\s*,"""),
            Regex("""\.put(?:Boolean|String|Int|Long|Float|StringSet)\(\s*$key\s*,"""),
        )
        val files = sourceRoot.walkTopDown().filter { it.extension == "kt" }.sortedBy { it.path }.map { file ->
            file.name to file.readLines().filterNot { line ->
                val t = line.trim()
                t.startsWith("//") || t.startsWith("*") || t.startsWith("/*")
            }.joinToString("\n")
        }.filter { Regex("""SharedPreferences|Prefs\b|prefs""").containsMatchIn(it.second) }.toList()

        val qualified = HashMap<String, String>()
        val byName = HashMap<String, MutableSet<String>>()
        for ((_, text) in files) {
            val types = typeName.findAll(text).map { it.range.first to it.groupValues[1] }.toList()
            for (m in declaration.findAll(text)) {
                val (name, value) = m.destructured
                types.lastOrNull { it.first < m.range.first }?.let { qualified["${it.second}.$name"] = value }
                byName.getOrPut(name) { mutableSetOf() }.add(value)
            }
        }
        val keys = mutableSetOf<String>()
        val computed = mutableSetOf<String>()
        for ((file, text) in files) {
            val local = declaration.findAll(text).associate { it.groupValues[1] to it.groupValues[2] }
            for (m in uses.asSequence().flatMap { it.findAll(text) }) {
                val e = m.groupValues[1].trim()
                if (e.startsWith("R.")) continue
                if (e.startsWith("\"")) {
                    keys.add(e.trim('"').replace(Regex("""\$\{[^}]*\}|\$\w+"""), "*"))
                    continue
                }
                if (Regex("""[\w.]+""").matches(e)) {
                    val parts = e.split(".")
                    val name = parts.last()
                    var value: String? = null
                    if (parts.size > 1 && parts[parts.size - 2] !in setOf("K", "Keys")) {
                        value = qualified["${parts[parts.size - 2]}.$name"]
                    }
                    value = value ?: local[name] ?: byName[name]?.singleOrNull()
                    if (value != null) {
                        keys.add(value)
                        continue
                    }
                }
                computed.add("$file: $e")
            }
            // Keys reached through a wrapper: the constants a preferences file declares.
            if (Regex("""getSharedPreferences|NoopPrefs\.of""").containsMatchIn(text)) {
                for (m in constant.findAll(text)) {
                    val (name, value) = m.destructured
                    if (name.startsWith("KEY") || Regex("""[a-z]\w*(\.\w+)+""").matches(value)) keys.add(value)
                }
            }
        }
        return keys to computed
    }
}
