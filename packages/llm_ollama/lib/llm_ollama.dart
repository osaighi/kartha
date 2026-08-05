/// [IntentParser] backed by Ollama Cloud.
///
/// `gemma4:31b` is the default because Spike C measured it best of the models
/// reachable on the free tier — 96% on the golden corpus and 4.5x faster than
/// the runner-up — and because its Apache-2.0 weights can be self-hosted,
/// which keeps the tier-1 privacy path open.
///
/// Ollama Cloud does not support structured outputs; the schema is enforced by
/// [IntentParser]'s own validator and retries.
library;

/// No request may hang forever.
///
/// HttpClient defaults to no connection timeout, and its idle timeout only
/// covers pooled sockets — a connection that opens and then goes quiet, which
/// is the ordinary failure of a phone losing signal in a tunnel, waits for
/// ever. In the app that left _busy stuck true, every control disabled and the
/// status frozen mid-word, with no way out but killing it. At the wheel.


import 'dart:convert';
import 'dart:io';

import 'package:kartha_core/kartha_core.dart';

class OllamaIntentParser extends IntentParser {
  OllamaIntentParser({
    required this.apiKey,
    this.model = 'gemma4:31b',
    Uri? baseUrl,
    HttpClient? client,
  })  : baseUrl = baseUrl ?? Uri.parse('https://ollama.com'),
        _client = (client ?? HttpClient())
          ..connectionTimeout = const Duration(seconds: 10);

  final String apiKey;
  final String model;
  final Uri baseUrl;
  final HttpClient _client;

  @override
  Future<String> complete(String system, String user) async {
    final req = await _client.postUrl(baseUrl.resolve('/api/chat'));
    req.headers.contentType = ContentType.json;
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $apiKey');
    req.write(jsonEncode({
      'model': model,
      'messages': [
        {'role': 'system', 'content': system},
        {'role': 'user', 'content': user},
      ],
      'stream': false,
      'options': {'temperature': 0},
    }));

    final res = await req.close().timeout(const Duration(seconds: 35));
    final text = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 35));
    final json = jsonDecode(text) as Map<String, dynamic>;
    if (json['error'] != null) throw HttpException('ollama: ${json['error']}');
    // `message.thinking` is separate on reasoning models; content is clean.
    return ((json['message'] as Map)['content'] as String?) ?? '';
  }

  void close() => _client.close(force: true);
}
