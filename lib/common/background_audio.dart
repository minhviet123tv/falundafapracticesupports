import 'package:audio_session/audio_session.dart' as audio_session;
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';

/// Phiên nghe kiểu nhạc: tiếp tục khi tắt màn hình (iOS cần UIBackgroundModes audio).
class BackgroundAudio {
  BackgroundAudio._();

  static Future<void> activateSession() async {
    try {
      final session = await audio_session.AudioSession.instance;
      await session.configure(const audio_session.AudioSessionConfiguration.music());
      await session.setActive(true);
    } catch (e) {
      debugPrint('BackgroundAudio.activateSession: $e');
    }
  }

  static Future<void> configurePlayer(AudioPlayer player) async {
    await activateSession();
    try {
      await player.setAudioContext(
        AudioContext(
          android: const AudioContextAndroid(
            isSpeakerphoneOn: false,
            stayAwake: true,
            contentType: AndroidContentType.music,
            usageType: AndroidUsageType.media,
            audioFocus: AndroidAudioFocus.gain,
          ),
          iOS: AudioContextIOS(
            category: AVAudioSessionCategory.playback,
          ),
        ),
      );
      await player.setReleaseMode(ReleaseMode.stop);
    } catch (e) {
      debugPrint('BackgroundAudio.configurePlayer: $e');
    }
  }
}
