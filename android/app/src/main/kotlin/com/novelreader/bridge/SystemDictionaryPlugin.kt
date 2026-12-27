package com.novelreader.bridge

import android.app.Activity
import android.content.Intent
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

object SystemDictionaryPlugin {
    private const val CHANNEL = "com.novelreader/system_dictionary"

    fun register(activity: Activity, messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            if (call.method == "lookup") {
                val word = call.argument<String>("word")?.trim().orEmpty()
                if (word.isEmpty()) {
                    result.success(false)
                    return@setMethodCallHandler
                }
                val intent = Intent(Intent.ACTION_PROCESS_TEXT).apply {
                    type = "text/plain"
                    putExtra(Intent.EXTRA_PROCESS_TEXT, word)
                    putExtra(Intent.EXTRA_PROCESS_TEXT_READONLY, true)
                }
                try {
                    activity.startActivity(Intent.createChooser(intent, "系统查词：$word"))
                    result.success(true)
                } catch (e: Exception) {
                    result.error("LOOKUP_ERR", e.message, null)
                }
            } else {
                result.notImplemented()
            }
        }
    }
}
