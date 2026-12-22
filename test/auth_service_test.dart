import 'dart:async';
import 'package:favorite_collection_sale/screens/auth/auth_screen.dart';
import 'package:favorite_collection_sale/services/auth_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('AuthService.normalizeEmail', () {
    test('trims whitespace and lowercases valid Gmail and non-Gmail emails', () {
      expect(
        AuthService.normalizeEmail('  Customer.Name@GMAIL.COM  '),
        'customer.name@gmail.com',
      );
      expect(
        AuthService.normalizeEmail('shop@example.org'),
        'shop@example.org',
      );
    });

    test('rejects empty inputs and phone numbers', () {
      expect(
        () => AuthService.normalizeEmail(''),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => AuthService.normalizeEmail('   '),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => AuthService.normalizeEmail('09055230337'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('Phone sign-in is disabled'),
          ),
        ),
      );
      expect(
        () => AuthService.normalizeEmail('+2349055230337'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('Phone sign-in is disabled'),
          ),
        ),
      );
    });

    test('rejects malformed email addresses', () {
      for (final bad in ['user@', '@gmail.com', 'user@domain', 'user@domain.c']) {
        expect(
          () => AuthService.normalizeEmail(bad),
          throwsA(isA<FormatException>()),
          reason: 'Expected FormatException for $bad',
        );
      }
    });
  });

  group('AuthService rate limit & error mapping', () {
    test('checkOtpRateLimit normalizes key and enforces 3/day cap', () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      SharedPreferences.setMockInitialValues({
        'otp_log_user@gmail.com': '[${now - 1000}, ${now - 2000}]',
      });

      final allowed = await AuthService.checkOtpRateLimit('  User@Gmail.com ');
      expect(allowed.isAllowed, true);
      expect(allowed.remainingAttempts, 1);
      expect(allowed.normalizedEmail, 'user@gmail.com');

      SharedPreferences.setMockInitialValues({
        'otp_log_user@gmail.com': '[$now, ${now - 1000}, ${now - 2000}]',
      });
      final blocked = await AuthService.checkOtpRateLimit('user@gmail.com');
      expect(blocked.isAllowed, false);
      expect(blocked.remainingAttempts, 0);
    });

    test('maps ClientException, AuthRetryableFetchException, and TimeoutException to friendly network error', () {
      final clientErr = ClientException(
        'Failed to fetch',
        Uri.parse(AuthService.otpEndpoint),
      );
      final retryErr = AuthRetryableFetchException(message: 'Failed to fetch');
      final timeoutErr = TimeoutException('Timed out');

      expect(AuthService.isNetworkError(clientErr), true);
      expect(AuthService.isNetworkError(retryErr), true);
      expect(AuthService.isNetworkError(timeoutErr), true);
      expect(
        AuthService.mapAuthException(retryErr),
        AuthService.networkErrorMessage(),
      );
    });

    test('extracts cooldown and maps rate limit and expired OTP exceptions', () {
      const rateErr = AuthException(
        'For security purposes, you can only request this after 42 seconds.',
        statusCode: '429',
        code: 'over_email_send_rate_limit',
      );
      expect(AuthService.cooldownFromAuthException(rateErr), 42);
      expect(AuthService.mapAuthException(rateErr), contains('42 seconds'));

      const expiredErr = AuthException(
        'Token has expired or is invalid',
        statusCode: '403',
        code: 'otp_expired',
      );
      expect(
        AuthService.mapAuthException(expiredErr, isVerify: true),
        contains('Invalid or expired 6-digit code'),
      );

      const disabledErr = AuthException(
        'Email logins are disabled',
        statusCode: '400',
        code: 'email_provider_disabled',
      );
      expect(
        AuthService.mapAuthException(disabledErr),
        contains('Email sign-in is currently disabled'),
      );
    });
  });

  group('AuthScreen widget (email-only OTP)', () {
    testWidgets('shows email-only prompt and rejects phone input before calling Supabase', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: AuthScreen(isMandatoryGate: true),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Email Address'), findsOneWidget);
      expect(find.text('Send Verification Code'), findsOneWidget);
      expect(find.text('Email Address or Phone Number'), findsNothing);

      await tester.enterText(find.byType(TextFormField), '09055230337');
      await tester.tap(find.text('Send Verification Code'));
      await tester.pump();

      expect(
        find.text(
          'Phone sign-in is disabled. Please enter your email address (e.g., name@gmail.com).',
        ),
        findsOneWidget,
      );
    });
  });
}
