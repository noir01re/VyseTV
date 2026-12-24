import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vyse_tv/data/trackers/android_oauth_callback.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AndroidOAuthCallback.parseCallbackUri', () {
    test('parses valid access_token from fragment', () {
      final result = AndroidOAuthCallback.parseCallbackUri(
        'vysetv://anilist#access_token=abc&token_type=Bearer&expires_in=31536000',
      );
      expect(result, isA<OAuthCallbackSuccess>());
      expect((result as OAuthCallbackSuccess).accessToken, 'abc');
    });

    test('parses error and error_description from query', () {
      final result = AndroidOAuthCallback.parseCallbackUri(
        'vysetv://anilist?error=access_denied&error_description=nope',
      );
      expect(result, isA<OAuthCallbackError>());
      final error = result as OAuthCallbackError;
      expect(error.code, 'access_denied');
      expect(error.description, 'nope');
      expect(error.message, 'nope');
    });

    test('parses error and error_description from fragment', () {
      final result = AndroidOAuthCallback.parseCallbackUri(
        'vysetv://anilist#error=server_error&error_description=oops',
      );
      expect(result, isA<OAuthCallbackError>());
      final error = result as OAuthCallbackError;
      expect(error.code, 'server_error');
      expect(error.description, 'oops');
    });

    test('rejects missing or empty access_token', () {
      for (final uri in [
        'vysetv://anilist',
        'vysetv://anilist#token_type=Bearer',
        'vysetv://anilist#access_token=',
        'vysetv://anilist#access_token=%20%20',
      ]) {
        final result = AndroidOAuthCallback.parseCallbackUri(uri);
        expect(result, isA<OAuthCallbackError>(), reason: 'Expected error for $uri');
        expect((result as OAuthCallbackError).code, 'missing_token');
      }
    });

    test('rejects wrong scheme or host', () {
      for (final uri in [
        'https://anilist.co',
        'vysetv://other#access_token=x',
        'http://127.0.0.1:47853/anilist#access_token=x',
      ]) {
        final result = AndroidOAuthCallback.parseCallbackUri(uri);
        expect(result, isA<OAuthCallbackError>(), reason: 'Expected error for $uri');
        expect((result as OAuthCallbackError).code, 'invalid_redirect');
      }
    });

    test('rejects oversized URI (> 8 KB)', () {
      final padding = 'a' * (AndroidOAuthCallback.maxUriLength + 1);
      final result = AndroidOAuthCallback.parseCallbackUri(
        'vysetv://anilist#access_token=$padding',
      );
      expect(result, isA<OAuthCallbackError>());
      expect((result as OAuthCallbackError).code, 'oversized_uri');
    });
  });

  group('AndroidOAuthCallback waiter lifecycle', () {
    test('cancel completes active waiter with cancelled exception and is safe when idle', () async {
      final callback = AndroidOAuthCallback(bindChannel: false);
      expect(() => callback.cancel(), returnsNormally);

      final future = callback.start(timeout: const Duration(seconds: 5));
      expect(callback.hasActiveWaiter, isTrue);

      callback.cancel();
      expect(callback.hasActiveWaiter, isFalse);

      await expectLater(
        future,
        throwsA(
          isA<OAuthCallbackException>().having((e) => e.cancelled, 'cancelled', isTrue),
        ),
      );
    });

    test('single-shot completion ignores subsequent callbacks', () async {
      final callback = AndroidOAuthCallback(bindChannel: false);
      final future = callback.start(timeout: const Duration(seconds: 5));

      callback.handleUri('vysetv://anilist#access_token=first');
      callback.handleUri('vysetv://anilist#access_token=second');
      callback.handleUri('vysetv://anilist?error=access_denied');

      expect(await future, 'first');
      expect(callback.hasActiveWaiter, isFalse);
    });

    test('ignores wrong scheme/host without failing active waiter', () async {
      final callback = AndroidOAuthCallback(bindChannel: false);
      final future = callback.start(timeout: const Duration(seconds: 5));

      callback.handleUri('https://anilist.co');
      callback.handleUri('vysetv://other#access_token=x');
      expect(callback.hasActiveWaiter, isTrue);

      callback.handleUri('vysetv://anilist#access_token=valid');
      expect(await future, 'valid');
    });

    test('timeout completes with timeout error and clears active waiter', () async {
      final callback = AndroidOAuthCallback(bindChannel: false);
      final future = callback.start(timeout: const Duration(milliseconds: 20));

      await expectLater(
        future,
        throwsA(
          isA<OAuthCallbackException>().having((e) => e.code, 'code', 'timeout'),
        ),
      );
      expect(callback.hasActiveWaiter, isFalse);
    });

    test('replacing an active waiter cancels the previous one', () async {
      final callback = AndroidOAuthCallback(bindChannel: false);
      final first = callback.start(timeout: const Duration(seconds: 5));
      final second = callback.start(timeout: const Duration(seconds: 5));

      await expectLater(
        first,
        throwsA(
          isA<OAuthCallbackException>().having((e) => e.cancelled, 'cancelled', isTrue),
        ),
      );

      callback.handleUri('vysetv://anilist#access_token=second_token');
      expect(await second, 'second_token');
      expect(callback.hasActiveWaiter, isFalse);
    });

    test('consumeInitialUri delivers cold-start callback via MethodChannel', () async {
      const channel = MethodChannel(AndroidOAuthCallback.channelName);
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'consumeInitialUri') {
          return 'vysetv://anilist#access_token=cold_start';
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final callback = AndroidOAuthCallback(channel: channel);
      final token = await callback.start(timeout: const Duration(seconds: 5));
      expect(token, 'cold_start');
      expect(callback.hasActiveWaiter, isFalse);
    });
  });
}
