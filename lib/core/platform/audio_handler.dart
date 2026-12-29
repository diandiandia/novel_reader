import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';

/// 锁屏与系统媒体栏控制中心（接入 AudioService + iOS AVAudioSession 后台保活与中断监听）
class ReaderAudioHandler extends BaseAudioHandler {
  final AudioPlayer player = AudioPlayer();
  void Function()? onSkipNext;
  void Function()? onSkipPrev;
  void Function()? onTogglePlayPause;
  void Function()? onInterruptPause;
  void Function()? onInterruptResume;

  bool _sessionConfigured = false;
  StreamSubscription<AudioInterruptionEvent>? _interruptionSub;
  StreamSubscription<void>? _noisySub;

  Future<void> configureAudioSession() async {
    try {
      final session = await AudioSession.instance;
      if (!_sessionConfigured) {
        await session.configure(const AudioSessionConfiguration.speech());
        _interruptionSub?.cancel();
        _interruptionSub = session.interruptionEventStream.listen((event) {
          if (event.begin) {
            onInterruptPause?.call();
          } else if (event.type == AudioInterruptionType.pause) {
            onInterruptResume?.call();
          }
        });
        _noisySub?.cancel();
        _noisySub = session.becomingNoisyEventStream.listen((_) {
          onInterruptPause?.call();
        });
        _sessionConfigured = true;
      }
      await session.setActive(true);
    } catch (_) {
      // 无音频硬件或测试环境忽略会话初始化异常
    }
  }

  void updateNowPlaying({
    required String bookTitle,
    required String chapterTitle,
    required String roleName,
    required bool playing,
    Duration? duration,
  }) {
    mediaItem.add(MediaItem(
      id: '$bookTitle-$chapterTitle',
      album: bookTitle.isEmpty ? '静阅' : bookTitle,
      title: chapterTitle.isEmpty ? '[$roleName]' : '$chapterTitle · [$roleName]',
      artist: '静阅本地多角色听书',
      duration: duration,
    ));
    playbackState.add(playbackState.value.copyWith(
      controls: [
        MediaControl.skipToPrevious,
        playing ? MediaControl.pause : MediaControl.play,
        MediaControl.skipToNext,
        MediaControl.stop,
      ],
      systemActions: const {
        MediaAction.play,
        MediaAction.pause,
        MediaAction.playPause,
        MediaAction.skipToNext,
        MediaAction.skipToPrevious,
        MediaAction.stop,
      },
      playing: playing,
      processingState: AudioProcessingState.ready,
    ));
  }

  @override
  Future<void> play() async => onTogglePlayPause?.call();

  @override
  Future<void> pause() async => onTogglePlayPause?.call();

  @override
  Future<void> skipToNext() async => onSkipNext?.call();

  @override
  Future<void> skipToPrevious() async => onSkipPrev?.call();

  @override
  Future<void> stop() async {
    await player.stop();
    try {
      final session = await AudioSession.instance;
      await session.setActive(
        false,
        avAudioSessionSetActiveOptions:
            AVAudioSessionSetActiveOptions.notifyOthersOnDeactivation,
      );
    } catch (_) {
      // 无音频硬件或测试环境忽略会话释放异常
    }
    playbackState.add(playbackState.value.copyWith(
      playing: false,
      processingState: AudioProcessingState.idle,
    ));
    await super.stop();
  }

  Future<void> disposeResources() async {
    await _interruptionSub?.cancel();
    await _noisySub?.cancel();
    await player.dispose();
  }
}

/// 初始化全局 AudioService 单例，以真正连接 iOS MPNowPlayingInfoCenter 与 macOS Now Playing；
/// 若平台插件不可用（如单元测试/无原生宿主），平滑回退为独立实例。
Future<ReaderAudioHandler> initReaderAudioService() async {
  try {
    final handler = await AudioService.init<ReaderAudioHandler>(
      builder: ReaderAudioHandler.new,
      config: const AudioServiceConfig(
        androidNotificationChannelId: 'com.novelreader.tts',
        androidNotificationChannelName: '静阅多角色听书',
        androidNotificationOngoing: true,
        androidStopForegroundOnPause: true,
      ),
    );
    return handler;
  } catch (_) {
    return ReaderAudioHandler();
  }
}

final readerAudioHandlerProvider = Provider<ReaderAudioHandler>((ref) {
  return ReaderAudioHandler();
});
