package com.bontecou.syncmd.storage

import android.content.Context
import com.bontecou.syncmd.services.files.FileSort
import com.bontecou.syncmd.services.files.FileSortField
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * App-wide "show hidden files" choice for the file browser (issue #65). Each folder is its own
 * navigation entry with its own view model, so the toggle must live here to carry into
 * `.obsidian/` and survive app restarts.
 */
object FileBrowserPreferences {
    private const val PREFS = "file_browser"
    private const val KEY_SHOW_HIDDEN = "show_hidden"
    private val showHidden = MutableStateFlow<Boolean?>(null)

    fun showHidden(context: Context): StateFlow<Boolean?> {
        if (showHidden.value == null) {
            showHidden.value = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean(KEY_SHOW_HIDDEN, false)
        }
        return showHidden.asStateFlow()
    }

    fun setShowHidden(context: Context, value: Boolean) {
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean(KEY_SHOW_HIDDEN, value).apply()
        showHidden.value = value
    }

    private const val KEY_SORT_FIELD = "sort_field"
    private const val KEY_SORT_ASCENDING = "sort_ascending"
    private val sort = MutableStateFlow<FileSort?>(null)

    /** The persisted sort choice (name, ascending by default), shared by every folder. */
    fun sort(context: Context): StateFlow<FileSort?> {
        if (sort.value == null) {
            val prefs = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val field = runCatching { FileSortField.valueOf(prefs.getString(KEY_SORT_FIELD, null).orEmpty()) }.getOrDefault(FileSortField.NAME)
            sort.value = FileSort(field, prefs.getBoolean(KEY_SORT_ASCENDING, true))
        }
        return sort.asStateFlow()
    }

    fun setSort(context: Context, value: FileSort) {
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putString(KEY_SORT_FIELD, value.field.name).putBoolean(KEY_SORT_ASCENDING, value.ascending).apply()
        sort.value = value
    }
}
