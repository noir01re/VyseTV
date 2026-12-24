import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Parsed result of an Android OAuth redirect URI (`vysetv://anilist`).
sealed class OAuthCallbackResult {
  const OAuthCallbackResult();
}

/// Successful OAuth callback containing a non-empty access token.
final class OAuthCallbackSuccess extends OAuthCallbackResult {
  const OAuthCallbackSuccess(this.accessToken);

  final String accessToken;
}

/// Rejected or error OAuth callback.
final class OAuthCallbackError extends OAuthCallbackResult {
  const OAuthCallbackError(this.code, [this.description]);

  final String code;
  final String? description;

  String get message =>
      (description != null && description!.trim().isNotEmpty)
          ? description!.trim()
          : code;
}

/// Exception thrown by [AndroidOAuthCallback] following `LoopbackException` conventions.
class OAuthCallbackException implements Exception {
  const OAuthCallbackException(this.message, {this.code});

  final String message;
  final String? code;

  bool get cancelled => code == 'cancelled' || message == 'cancelled';

  @override
  String toString() => message;
}

/// Receives and parses native Android OAuth redirect callbacks over `vyse/oauth_callback`.
class AndroidOAuthCallback {
  AndroidOAuthCallback({
    MethodChannel? channel,
    bool bindChannel = true,
  }) : _channel = bindChannel ? (channel ?? const MethodChannel(channelName)) : null;

  static const String channelName = 'vyse/oauth_callback';
  static const String redirectScheme = 'vysetv';
  static const String redirectHost = 'anilist';
  static const String redirectUri = '$redirectScheme://$redirectHost';
  static const int maxUriLength = 8192;

  /// Shared instance for app-wide Android sign-in.
  static final AndroidOAuthCallback instance = AndroidOAuthCallback();

  final MethodChannel? _channel;
  Completer<String>? _waiting;
  Timer? _timeoutTimer;
  bool _handlerBound = false;

  /// Whether a sign-in callback waiter is currently active.
  bool get hasActiveWaiter => _waiting != null && !_waiting!.isCompleted;

  /// Pure parser for an incoming OAuth redirect URI.
  ///
  /// Accepts only `vysetv://anilist` URIs up to [maxUriLength] chars/bytes.
  /// Supports parameters in either the URL fragment (`#...`) or query (`?...`).
  static OAuthCallbackResult parseCallbackUri(String rawUri) {
    if (rawUri.length > maxUriLength || utf8.encode(rawUri).length > maxUriLength) {
      return const OAuthCallbackError(
        'oversized_uri',
        'Sign-in response was too large.',
      );
    }

    final Uri? uri = Uri.tryParse(rawUri);
    if (uri == null ||
        uri.scheme.toLowerCase() != redirectScheme ||
        uri.host.toLowerCase() != redirectHost) {
      return const OAuthCallbackError(
        'invalid_redirect',
        'Unexpected sign-in redirect.',
      );
    }

    final Map<String, String> fragmentParams = _safeParseQuery(uri.fragment);
    final Map<String, String> queryParams = uri.queryParameters;

    final String? error = _firstNonEmpty(fragmentParams['error'], queryParams['error']);
    if (error != null) {
      final String? description = _firstNonEmpty(
        fragmentParams['error_description'],
        queryParams['error_description'],
      );
      return OAuthCallbackError(error, description);
    }

    final String? token = _firstNonEmpty(
      fragmentParams['access_token'],
      queryParams['access_token'],
    );
    if (token == null) {
      return const OAuthCallbackError(
        'missing_token',
        'Sign-in response did not include an access token.',
      );
    }

    return OAuthCallbackSuccess(token);
  }

  /// Starts waiting for a single OAuth callback URI.
  ///
  /// Replaces and cancels any previously active waiter. On start, also checks
  /// `consumeInitialUri` on the native channel to pick up a cold-start redirect.
  Future<String> start({Duration timeout = const Duration(minutes: 5)}) async {
    cancel();

    final completer = Completer<String>();
    _waiting = completer;

    _timeoutTimer = Timer(timeout, () {
      if (_waiting == completer && !completer.isCompleted) {
        _clearWaiter(completer);
        debugPrint('VyseOAuth: callback_timeout');
        completer.completeError(
          const OAuthCallbackException('Sign-in timed out. Try again.', code: 'timeout'),
        );
      }
    });

    final channel = _channel;
    if (channel != null) {
      _bindHandler(channel);
      unawaited(_consumeInitialUri(channel, completer));
    }

    try {
      return await completer.future;
    } finally {
      _clearWaiter(completer);
    }
  }

  /// Cancels any active waiter without throwing.
  void cancel() {
    final waiter = _waiting;
    _timeoutTimer?.cancel();
    _timeoutTimer = null;
    _waiting = null;
    if (waiter != null && !waiter.isCompleted) {
      debugPrint('VyseOAuth: callback_cancelled');
      waiter.completeError(const OAuthCallbackException('cancelled', code: 'cancelled'));
    }
  }

  /// Parses [rawUri] and completes the active waiter once if applicable.
  ///
  /// Unrelated redirect URIs (`invalid_redirect`) are ignored without cancelling
  /// the active waiter. Subsequent callbacks after completion are ignored.
  OAuthCallbackResult handleUri(String rawUri) {
    final result = parseCallbackUri(rawUri);
    final waiter = _waiting;

    switch (result) {
      case OAuthCallbackSuccess(:final accessToken):
        debugPrint('VyseOAuth: callback_received status=ok has_waiter=${waiter != null && !waiter.isCompleted}');
        if (waiter != null && !waiter.isCompleted) {
          _clearWaiter(waiter);
          waiter.complete(accessToken);
        }
      case OAuthCallbackError(:final code):
        debugPrint('VyseOAuth: callback_received status=error code=$code has_waiter=${waiter != null && !waiter.isCompleted}');
        if (code == 'invalid_redirect') {
          return result;
        }
        if (waiter != null && !waiter.isCompleted) {
          _clearWaiter(waiter);
          waiter.completeError(OAuthCallbackException(result.message, code: code));
        }
    }

    return result;
  }

  void _bindHandler(MethodChannel channel) {
    if (_handlerBound) return;
    _handlerBound = true;
    channel.setMethodCallHandler((call) async {
      if (call.method == 'onUri') {
        final args = call.arguments;
        if (args is String) {
          handleUri(args);
        }
      }
      return null;
    });
  }

  Future<void> _consumeInitialUri(MethodChannel channel, Completer<String> completer) async {
    try {
      final initial = await channel.invokeMethod<String>('consumeInitialUri');
      if (initial != null && _waiting == completer && !completer.isCompleted) {
        handleUri(initial);
      }
    } on MissingPluginException {
      // No native channel registered (e.g. non-Android or unit test environment).
    } on PlatformException catch (e) {
      debugPrint('VyseOAuth: consume_initial_failed code=${e.code}');
    }
  }

  void _clearWaiter(Completer<String> completer) {
    if (_waiting == completer) {
      _timeoutTimer?.cancel();
      _timeoutTimer = null;
      _waiting = null;
    }
  }

  static Map<String, String> _safeParseQuery(String raw) {
    if (raw.isEmpty) return const {};
    try {
      return Uri.splitQueryString(raw);
    } on FormatException {
      return const {};
    }
  }

  static String? _firstNonEmpty(String? first, String? second) {
    if (first != null && first.trim().isNotEmpty) return first.trim();
    if (second != null && second.trim().isNotEmpty) return second.trim();
    return null;
  }
}
