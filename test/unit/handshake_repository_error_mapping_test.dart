import 'dart:io';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mockito/mockito.dart';
import 'package:secbizcard/core/errors/failure.dart';
import 'package:secbizcard/features/handshake/data/handshake_repository.dart';

class _MockFirebaseFunctions extends Mock implements FirebaseFunctions {
  @override
  HttpsCallable httpsCallable(String name, {HttpsCallableOptions? options}) =>
      super.noSuchMethod(
        Invocation.method(#httpsCallable, [name], {#options: options}),
        returnValue: _MockHttpsCallable(),
      ) as HttpsCallable;
}

class _MockHttpsCallable extends Mock implements HttpsCallable {
  @override
  Future<HttpsCallableResult<T>> call<T>([dynamic parameters]) =>
      super.noSuchMethod(
        Invocation.method(#call, [parameters]),
        returnValue: Future.value(_FakeResult<T>()),
      ) as Future<HttpsCallableResult<T>>;
}

class _FakeResult<T> extends Fake implements HttpsCallableResult<T> {
  _FakeResult([this._data]);
  final T? _data;
  @override
  T get data => _data as T;
}

void main() {
  group('mapFunctionsError', () {
    test('transient/connectivity codes map to ConnectionFailure(offline)', () {
      for (final code in kConnectivityFunctionCodes) {
        final failure = mapFunctionsError(code, 'UNAVAILABLE');
        expect(failure, isA<ConnectionFailure>(),
            reason: 'code "$code" should be treated as offline');
        expect(failure.message, 'offline');
      }
    });

    test('non-transient codes stay a ServerFailure with code + message', () {
      final failure = mapFunctionsError('unauthenticated', 'Missing token');
      expect(failure, isA<ServerFailure>());
      expect(failure.message, 'unauthenticated: Missing token');
    });

    test('null message falls back to "Unknown error" for ServerFailure', () {
      final failure = mapFunctionsError('invalid-argument', null);
      expect(failure, isA<ServerFailure>());
      expect(failure.message, 'invalid-argument: Unknown error');
    });
  });

  group('mapGenericError', () {
    test('SocketException maps to ConnectionFailure(offline)', () {
      final failure = mapGenericError(const SocketException('no route'));
      expect(failure, isA<ConnectionFailure>());
      expect(failure.message, 'offline');
    });

    test('a failed host lookup string maps to offline', () {
      final failure =
          mapGenericError(Exception('Failed host lookup: us-central1'));
      expect(failure, isA<ConnectionFailure>());
      expect(failure.message, 'offline');
    });

    test('an unrelated error stays a ServerFailure', () {
      final failure = mapGenericError(Exception('boom'));
      expect(failure, isA<ServerFailure>());
      expect(failure.message, contains('boom'));
    });
  });

  group('createHandshakeSession unauthenticated recovery', () {
    test('force-refreshes tokens and retries on unauthenticated', () async {
      final mockFunctions = _MockFirebaseFunctions();
      final mockCallable = _MockHttpsCallable();
      when(mockFunctions.httpsCallable('createHandshakeSession'))
          .thenReturn(mockCallable);

      var callCount = 0;
      when(mockCallable.call<dynamic>(any)).thenAnswer((_) async {
        callCount++;
        if (callCount == 1) {
          throw FirebaseFunctionsException(
            code: 'unauthenticated',
            message: 'Unauthenticated',
          );
        }
        return _FakeResult<dynamic>({
          'sessionId': 'AbC123',
          'url': 'https://ixo.app/AbC123',
        });
      });

      var refreshCount = 0;
      final repo = HandshakeRepository(
        mockFunctions,
        refreshAuthTokens: () async {
          refreshCount++;
        },
      );

      final result = await repo.createHandshakeSession();
      expect(refreshCount, 1);
      expect(callCount, 2);
      expect(result.isRight(), isTrue);
      result.fold(
        (l) => fail('Expected success, got $l'),
        (session) {
          expect(session.sessionId, 'AbC123');
          expect(session.url, 'https://ixo.app/AbC123');
        },
      );
    });
  });
}
