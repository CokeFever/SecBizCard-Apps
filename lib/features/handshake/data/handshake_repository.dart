import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_app_check/firebase_app_check.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:fpdart/fpdart.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:secbizcard/core/errors/failure.dart';
import 'package:secbizcard/features/handshake/data/handshake_session.dart';

part 'handshake_repository.g.dart';

/// Firebase Functions error codes that mean "could not reach the backend"
/// rather than a genuine application error. When the device is offline (or the
/// gRPC channel is cold after a resume) the callable fails with one of these.
const Set<String> kConnectivityFunctionCodes = {
  'unavailable',
  'internal',
  'deadline-exceeded',
};

/// Maps a `FirebaseFunctionsException` (code + message) to a [Failure].
///
/// Connectivity/transient codes become a [ConnectionFailure] carrying the
/// stable `'offline'` sentinel, so the UI can show a friendly "no internet"
/// message with a Retry button instead of the raw gRPC string
/// ("unavailable: UNAVAILABLE"). Everything else (auth, invalid-argument, …)
/// stays a [ServerFailure] carrying the original code + message so a genuine
/// backend problem is not hidden. Pure so it can be unit-tested directly.
Failure mapFunctionsError(String code, String? message) {
  if (kConnectivityFunctionCodes.contains(code)) {
    return const ConnectionFailure('offline');
  }
  return ServerFailure('$code: ${message ?? 'Unknown error'}');
}

/// Maps a non-`FirebaseFunctionsException` error thrown while creating a
/// handshake session. A no-connectivity error (e.g. a `SocketException`) is
/// treated as offline; anything else is a generic [ServerFailure].
Failure mapGenericError(Object e) {
  final text = e.toString().toLowerCase();
  if (e is SocketException ||
      text.contains('socketexception') ||
      text.contains('failed host lookup') ||
      text.contains('network is unreachable') ||
      text.contains('connection refused') ||
      text.contains('connection closed')) {
    return const ConnectionFailure('offline');
  }
  return ServerFailure(e.toString());
}

@riverpod
HandshakeRepository handshakeRepository(Ref ref) {
  // Use us-central1 explicitly with the default Firebase app to ensure auth tokens are passed
  return HandshakeRepository(
    FirebaseFunctions.instanceFor(app: Firebase.app(), region: 'us-central1'),
  );
}

Future<void> _defaultRefreshAuthTokens() async {
  try {
    await FirebaseAuth.instance.currentUser?.getIdToken(true);
  } catch (_) {
    // Best-effort: continue so App Check refresh or retry can still run.
  }
  try {
    await FirebaseAppCheck.instance.getToken(true);
  } catch (_) {
    // Best-effort: continue even if App Check refresh fails.
  }
}

class HandshakeRepository {
  final FirebaseFunctions _functions;
  final Future<void> Function() _refreshAuthTokens;

  HandshakeRepository(
    this._functions, {
    Future<void> Function()? refreshAuthTokens,
  }) : _refreshAuthTokens = refreshAuthTokens ?? _defaultRefreshAuthTokens;

  /// Creates a handshake session and returns the deep-link URL (with 6-char
  /// hash) plus the session id. The authoritative expiry is read separately
  /// from the session document (server `expiresAt`).
  Future<Either<Failure, HandshakeSession>> createHandshakeSession({
    bool batchApproval = true,
  }) async {
    // Retry transient connectivity failures. When the app returns from the
    // background the Functions gRPC channel is often still cold/reconnecting,
    // so the first call fails with `unavailable` (the "Error: unavailable:
    // UNAVAILABLE" the user saw on resume). A couple of short backoff retries
    // let the channel reconnect, so the QR regenerates itself instead of
    // freezing on an error that a manual "Retry" would have fixed anyway.
    const transientCodes = {'unavailable', 'internal', 'deadline-exceeded'};
    const maxAttempts = 3;
    FirebaseFunctionsException? lastError;

    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      try {
        final callable = _functions.httpsCallable('createHandshakeSession');
        // No context needed initially.
        final result = await callable.call({'batchApproval': batchApproval});

        final url = result.data['url'] as String?;
        if (url == null) {
          return left(const ServerFailure('Failed to generate URL'));
        }

        // Prefer the server-provided sessionId; fall back to parsing the URL.
        final segments = Uri.parse(url).pathSegments;
        final sessionId = (result.data['sessionId'] as String?) ??
            (segments.isNotEmpty ? segments.last : null);
        if (sessionId == null || sessionId.isEmpty) {
          return left(const ServerFailure('Failed to resolve session id'));
        }

        return right(HandshakeSession(url: url, sessionId: sessionId));
      } on FirebaseFunctionsException catch (e) {
        lastError = e;
        // After a long idle or cold resume on iOS/Android, the cached Auth ID
        // token (1h TTL) or App Check attestation token can be stale on the
        // first call, producing `unauthenticated: Unauthenticated`. Force-refresh
        // both tokens once and retry before surfacing an error to the user.
        if (e.code == 'unauthenticated' && attempt < maxAttempts - 1) {
          await _refreshAuthTokens();
          await Future<void>.delayed(
            Duration(milliseconds: 400 + attempt * 500),
          );
          continue;
        }
        // Only retry transient/connectivity errors; fail fast on other errors
        // (invalid-argument, permission-denied, etc.).
        final isTransient = transientCodes.contains(e.code);
        if (!isTransient || attempt == maxAttempts - 1) {
          return left(mapFunctionsError(e.code, e.message));
        }
        // Backoff before retrying so the channel can reconnect: 400ms, 900ms.
        await Future<void>.delayed(Duration(milliseconds: 400 + attempt * 500));
      } catch (e) {
        return left(mapGenericError(e));
      }
    }
    // Unreachable in practice (loop returns), but satisfies the analyzer.
    return left(mapFunctionsError(
        lastError?.code ?? 'unknown', lastError?.message));
  }

  /// Receiver sends a request to the Sender
  Future<Either<Failure, Unit>> requestHandshake(
    String sessionId,
    Map<String, dynamic> receiverProfileLimited,
  ) async {
    try {
      final callable = _functions.httpsCallable('requestHandshake');
      await callable.call({
        'sessionId': sessionId,
        'receiverProfile': receiverProfileLimited,
      });
      return right(unit);
    } on FirebaseFunctionsException catch (e) {
      return left(ServerFailure(e.message ?? 'Unknown error'));
    } catch (e) {
      return left(ServerFailure(e.toString()));
    }
  }

  /// Sender responds to the request (Approve/Reject)
  Future<Either<Failure, Unit>> respondToHandshake(
    String sessionId, {
    required bool accept,
    Map<String, dynamic>? encryptedPayload,
  }) async {
    try {
      final callable = _functions.httpsCallable('respondToHandshake');
      await callable.call({
        'sessionId': sessionId,
        'accept': accept,
        if (accept && encryptedPayload != null) 'payload': encryptedPayload,
      });
      return right(unit);
    } on FirebaseFunctionsException catch (e) {
      return left(ServerFailure(e.message ?? 'Unknown error'));
    } catch (e) {
      return left(ServerFailure(e.toString()));
    }
  }

  /// Receiver returns their profile data to the Sender
  Future<Either<Failure, Unit>> returnHandshake(
    String sessionId,
    Map<String, dynamic> returnPayload,
  ) async {
    try {
      final callable = _functions.httpsCallable('returnHandshake');
      await callable.call({'sessionId': sessionId, 'payload': returnPayload});
      return right(unit);
    } on FirebaseFunctionsException catch (e) {
      return left(ServerFailure(e.message ?? 'Unknown error'));
    } catch (e) {
      return left(ServerFailure(e.toString()));
    }
  }

  /// Listen to session status changes (for both Sender and Receiver)
  /// Note: This usually requires Firestore snapshot listener on the session document.
  /// We assume the client can access the session document `handshakes/{sessionId}` directly
  /// or via a callable wrapper if we want to hide Firestore.
  /// Given "Zero Knowledge Server" principle, direct Firestore access with security rules is typical pattern.
  Stream<DocumentSnapshot<Map<String, dynamic>>> listenToSession(
    String sessionId,
  ) {
    return FirebaseFirestore.instance
        .collection('handshakes')
        .doc(sessionId)
        .snapshots();
  }
}
