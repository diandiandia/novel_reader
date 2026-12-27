package com.example.novel_reader

import com.novelreader.bridge.KeepScreenOnPlugin
import com.novelreader.bridge.SystemDictionaryPlugin
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : AudioServiceActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        SystemDictionaryPlugin.register(this, messenger)
        KeepScreenOnPlugin.register(this, messenger)
    }
}
