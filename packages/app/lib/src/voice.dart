/// Speech out and speech in.
///
/// The port the domain has been missing: `DriverPrompt` knows what to say and
/// what answers to accept, but nothing could speak or listen. This is the
/// thinnest thing that closes that gap.
library;

import 'package:flutter/services.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:kartha_core/kartha_core.dart';
import 'package:speech_to_text/speech_to_text.dart';

class Voice {
  Voice({FlutterTts? tts, SpeechToText? stt})
    : _tts = tts ?? FlutterTts(),
      _stt = stt ?? SpeechToText();

  final FlutterTts _tts;
  final SpeechToText _stt;
  bool _sttReady = false;

  /// Native audio focus. Without it the instruction plays over the car's
  /// music and the driver loses the first words to the mix rather than to
  /// inattention.
  static const _audio = MethodChannel('kartha/audio');

  static const _share = MethodChannel('kartha/share');

  /// Hand [body] to the system share sheet.
  static Future<void> shareText(String body) async {
    try {
      await _share.invokeMethod<void>('text', {'body': body});
    } catch (_) {
      // A share sheet that fails to open must not take the drive with it.
    }
  }

  /// The lock-screen instruction, updated as the drive goes.
  ///
  /// Separate from the foreground-service notification, whose text geolocator
  /// fixes when the stream opens. This is what lets the driver glance at the
  /// lock screen, or use another app, without losing the next turn.
  static Future<void> guidanceNotice(String title, String text) async {
    try {
      await _audio.invokeMethod<void>('guidanceNotice', {
        'title': title,
        'text': text,
      });
    } catch (_) {}
  }

  static Future<void> clearGuidanceNotice() async {
    try {
      await _audio.invokeMethod<void>('clearGuidanceNotice');
    } catch (_) {}
  }

  /// Schedule a departure reminder, fired by the system at [at] even if the
  /// app is closed. [title] and [text] are what the notification shows.
  static Future<void> scheduleDeparture(
    DateTime at,
    String title,
    String text,
  ) async {
    try {
      await _audio.invokeMethod<void>('scheduleDeparture', {
        'atMillis': at.millisecondsSinceEpoch,
        'title': title,
        'text': text,
      });
    } catch (_) {}
  }

  static Future<void> cancelDeparture() async {
    try {
      await _audio.invokeMethod<void>('cancelDeparture');
    } catch (_) {}
  }

  /// Keep the screen on while guiding. A phone that sleeps on a mount is
  /// useless, and the driver finds out at the junction.
  static Future<void> keepScreenAwake(bool on) async {
    try {
      await _audio.invokeMethod<void>(on ? 'keepAwake' : 'allowSleep');
    } catch (_) {
      // Losing the screen is bad; crashing over it is worse.
    }
  }

  /// Voices the device actually has, for the settings screen. A driver stuck
  /// with a voice they dislike stops listening to it.
  Future<List<String>> voices() async {
    try {
      final raw = await _tts.getVoices as List?;
      return [
        for (final v in raw ?? const [])
          if (v is Map && (v['locale'] as String?)?.startsWith('fr') == true)
            v['name'] as String,
      ];
    } catch (_) {
      return const [];
    }
  }

  Future<void> useVoice(String name) async {
    try {
      await _tts.setVoice({'name': name, 'locale': 'fr-FR'});
    } catch (_) {
      // An unavailable voice must not break guidance.
    }
  }

  Future<void> init() async {
    await _tts.setLanguage('fr-FR');
    await _tts.setSpeechRate(0.5); // in-car default is too fast to parse
    await _tts.awaitSpeakCompletion(true);
    _sttReady = await _stt.initialize();
  }

  bool get canListen => _sttReady;

  /// Make listening available *now*, prompting for the microphone permission if
  /// it is not yet granted — called when the driver taps "Demander", so the
  /// request appears in context rather than being a silent no-op. Re-running
  /// initialize re-requests the permission when a previous attempt was denied
  /// without "don't ask again"; returns whether the mic is usable afterwards.
  Future<bool> requestListen() async {
    if (_sttReady) return true;
    try {
      _sttReady = await _stt.initialize();
    } catch (_) {
      _sttReady = false;
    }
    return _sttReady;
  }

  /// Silence, enforced here rather than at each call site.
  ///
  /// Fifteen places speak, and whether each remembered to check the mute flag
  /// was a matter of who wrote it: the first instruction at departure did not,
  /// so a driver who had asked for silence was spoken to the moment the trip
  /// began. A rule that has to be repeated fifteen times is a rule that will
  /// be missed; this one cannot be.
  bool muted = false;

  /// Speak, with the music ducked for exactly as long as it takes.
  ///
  /// Focus is released in a `finally`: holding it after a failed utterance
  /// would leave the car's music quiet with nothing to explain why.
  /// [force] is for speech the driver just asked for — the voice preview in
  /// settings. Mute means "do not interrupt me", not "never make a sound when
  /// I press the button that makes a sound"; without this exception, choosing
  /// a voice while muted would play nothing and the picker would be useless.
  Future<void> say(String text, {bool force = false}) async {
    if (muted && !force) return;
    try {
      await _audio.invokeMethod<void>('duck');
    } catch (_) {
      // Not fatal — speaking over the music beats not speaking.
    }
    try {
      await _tts.speak(text);
    } finally {
      try {
        await _audio.invokeMethod<void>('release');
      } catch (_) {}
    }
  }

  Future<void> stop() async {
    await _tts.stop();
    await _stt.stop();
  }

  /// Speak the prompt, then listen for an answer.
  ///
  /// Listening starts only after speaking finishes: overlapping them makes the
  /// recogniser hear the prompt. Returns null if nothing was understood, in
  /// which case the buttons remain the only way to decide — guessing would
  /// send the driver down the wrong road.
  Future<DriverChoice?> ask(
    DriverPrompt prompt, {
    Duration listenFor = const Duration(seconds: 6),
    bool announce = true,
  }) async {
    // Muted means "do not talk to me", and the question is on screen with
    // buttons big enough to answer by hand. Speaking it anyway — or listening
    // for an answer to something never asked aloud — would both be wrong.
    if (muted) return null;
    // [announce] false when the situation was just described by the trip
    // briefing: the buttons are up and we only need to listen, not repeat the
    // question the copilot has already asked.
    if (announce) await say(prompt.spoken);
    if (!_sttReady) return null;

    String heard = '';
    await _stt.listen(
      onResult: (r) => heard = r.recognizedWords,
      listenOptions: SpeechListenOptions(
        listenFor: listenFor,
        localeId: 'fr_FR',
      ),
    );

    // Poll until the recogniser settles or the window closes.
    final deadline = DateTime.now().add(listenFor + const Duration(seconds: 1));
    while (_stt.isListening && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    await _stt.stop();

    return heard.isEmpty ? null : prompt.interpret(heard);
  }

  /// Free-form dictation, for stating an intent.
  Future<String?> listenForUtterance({
    Duration listenFor = const Duration(seconds: 8),
  }) async {
    if (!_sttReady) return null;
    String heard = '';
    await _stt.listen(
      onResult: (r) => heard = r.recognizedWords,
      listenOptions: SpeechListenOptions(
        listenFor: listenFor,
        localeId: 'fr_FR',
      ),
    );
    final deadline = DateTime.now().add(listenFor + const Duration(seconds: 1));
    while (_stt.isListening && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    await _stt.stop();
    return heard.isEmpty ? null : heard;
  }
}
