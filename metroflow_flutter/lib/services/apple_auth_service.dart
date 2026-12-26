import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:sign_in_with_apple/sign_in_with_apple.dart';

/// Result of a successful Apple sign-in — the raw materials the backend's
/// `POST /auth/apple` route needs to verify the user and mint an app session.
class AppleSignInResult {
  const AppleSignInResult({
    required this.identityToken,
    required this.authorizationCode,
    required this.userIdentifier,
    this.givenName,
    this.familyName,
    this.email,
  });

  /// Apple's signed JWT identifying the user — verified server-side against
  /// Apple's public keys (the same role the Google ID token plays).
  final String identityToken;

  /// One-time code the backend MAY exchange for a refresh token; sent for
  /// auditability/parity with Apple's server-to-server flow.
  final String authorizationCode;

  /// Stable Apple user identifier (same value for every future sign-in on
  /// apps under the same Apple Developer team).
  final String userIdentifier;

  /// ONLY present on the FIRST grant (user hides email / subsequent grants
  /// return nulls) — the client must forward them on that first grant so the
  /// backend can store a displayable name.
  final String? givenName;
  final String? familyName;

  /// The user's email (real or Apple relay address). First grant + any
  /// later sign-in where Apple still shares it.
  final String? email;
}

/// Error thrown when Apple sign-in fails for a reason that is safe to show
/// directly to the user ([message] is already friendly).
class AppleSignInException implements Exception {
  AppleSignInException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Thin wrapper around `sign_in_with_apple` used for Apple SSO (iOS).
///
/// Mirrors [GoogleAuthService]: returns null when the user cancels, throws
/// [AppleSignInException] with a user-friendly message on real failures, and
/// hands back the [AppleSignInResult] to be exchanged on the backend via
/// `POST /auth/apple { identityToken, authorizationCode, user }`.
class AppleAuthService {
  static final AppleAuthService _instance = AppleAuthService._internal();
  factory AppleAuthService() => _instance;

  AppleAuthService._internal();

  /// Sign In with Apple is only offered on iOS (Guideline 4.8 requires it
  /// exactly where third-party logins are shown; Android uses Google SSO).
  /// kIsWeb guard first — Platform must never be touched on web.
  bool get isSupported => !kIsWeb && Platform.isIOS;

  /// Opens the Apple sign-in sheet (with full name + email scopes so the
  /// backend can register the account) and resolves the credential.
  ///
  /// Returns `null` when the user cancelled the sheet — not an error.
  Future<AppleSignInResult?> signIn() async {
    if (!isSupported) {
      throw AppleSignInException(
        'Sign in with Apple is available on iPhone and iPad. Please continue '
        'with your email and password.',
      );
    }

    try {
      final credential = await SignInWithApple.getAppleIDCredential(
        scopes: const <AppleIDAuthorizationScopes>[
          AppleIDAuthorizationScopes.fullName,
          AppleIDAuthorizationScopes.email,
        ],
      );

      final identityToken = _clean(credential.identityToken);
      final authorizationCode = _clean(credential.authorizationCode);
      if (identityToken == null || identityToken.isEmpty) {
        throw AppleSignInException(
          'Apple sign-in did not return an identity token. Please try again '
          'or continue with your email and password.',
        );
      }

      return AppleSignInResult(
        identityToken: identityToken,
        authorizationCode: authorizationCode ?? '',
        userIdentifier: _clean(credential.userIdentifier) ?? '',
        givenName: _clean(credential.givenName),
        familyName: _clean(credential.familyName),
        email: _clean(credential.email),
      );
    } on SignInWithAppleAuthorizationException catch (e) {
      if (e.code == AuthorizationErrorCode.canceled) {
        // User closed the Apple sheet — not an error.
        return null;
      }
      throw AppleSignInException(_mapAuthorizationError(e));
    } on SignInWithAppleNotSupportedException {
      throw AppleSignInException(
        'Sign in with Apple is not available on this device. Please continue '
        'with your email and password.',
      );
    } on PlatformException catch (e) {
      // Belt & braces: some plugin paths surface cancellation as a raw
      // PlatformException (iOS ASAuthorizationError.canceled = 1001).
      final detailCode = (e.details is Map)
          ? (e.details as Map)['code']
          : e.details;
      if (e.code.toUpperCase().contains('CANCEL') || detailCode == 1001) {
        return null;
      }
      // ASAuthorizationError.unknown (1000): the Apple sheet never appears
      // and the call fails instantly, before any network request — the app
      // build was signed WITHOUT the Sign In with Apple capability in its
      // provisioning profile. Say so precisely instead of the generic text.
      if (e.code == '1000' || detailCode == 1000) {
        throw AppleSignInException(
          'Sign in with Apple is not set up in this app build. Please '
          'update the app from the App Store, or contact support if this '
          'persists.',
        );
      }
      throw AppleSignInException(_mapError(e));
    } on AppleSignInException {
      rethrow;
    } catch (e) {
      throw AppleSignInException(_mapError(e));
    }
  }

  /// Maps plugin-level authorization failures to friendly messages.
  /// `canceled` is handled upstream and never reaches here.
  String _mapAuthorizationError(SignInWithAppleAuthorizationException e) {
    // Diagnostic: log the RAW error so a user-reported "failed instantly"
    // can be traced to its ASAuthorization code (e.g. 1000 = the installed
    // build lacks the Sign In with Apple capability in its provisioning
    // profile — no sheet, no network call).
    debugPrint('AppleSignIn authorization error: code=${e.code} ${e.message}');
    switch (e.code) {
      case AuthorizationErrorCode.invalidResponse:
      case AuthorizationErrorCode.notHandled:
        return 'Sign in with Apple is blocked by the app configuration. '
            'Please update the app or contact support.';
      case AuthorizationErrorCode.unknown:
        // ASAuthorizationError.unknown (1000) — capability missing from the
        // build's provisioning profile.
        return 'Sign in with Apple is not set up in this app build. Please '
            'update the app from the App Store, or contact support if this '
            'persists.';
      default:
        return 'Apple sign-in failed. Please try again or continue with your '
            'email and password.';
    }
  }

  static String? _clean(String? value) {
    if (value == null) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  String _mapError(Object error) {
    // Diagnostic: keep the raw error in logs — a device-side "failed
    // instantly" report is only traceable through it.
    debugPrint('AppleSignIn raw error: $error');
    final raw = error.toString().toLowerCase();
    if (raw.contains('network') ||
        raw.contains('-1009') ||
        raw.contains('nsurlerrordomain')) {
      return 'Network error while contacting Apple. Please check your '
          'internet connection and try again.';
    }
    if (raw.contains('invalid_response') || raw.contains('key')) {
      return 'Sign in with Apple is blocked by the app configuration. Please '
          'update the app or contact support.';
    }
    // Raw iOS error 1000 (unknown) — capability missing from the build's
    // provisioning profile; the sheet never appears.
    if (raw.contains('error 1000') || raw.contains('code 1000')) {
      return 'Sign in with Apple is not set up in this app build. Please '
          'update the app from the App Store, or contact support if this '
          'persists.';
    }
    return 'Apple sign-in failed. Please try again or continue with your '
        'email and password.';
  }

  /// Apple sign-in holds no persistent client session (the sheet is shown
  /// fresh every time), so logout is a no-op — kept for parity with
  /// [GoogleAuthService.signOut] call sites.
  Future<void> signOut() async {}
}
