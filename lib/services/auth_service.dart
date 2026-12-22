import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' show ClientException;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../config/supabase_config.dart';

class OtpRateLimitResult {
  final bool isAllowed;
  final int remainingAttempts;
  final String? errorMessage;
  final String? normalizedEmail;

  const OtpRateLimitResult({
    required this.isAllowed,
    required this.remainingAttempts,
    this.errorMessage,
    this.normalizedEmail,
  });
}

class AuthService {
  static SupabaseClient get _client => Supabase.instance.client;

  static const String otpEndpoint = '${SupabaseConfig.url}/auth/v1/otp';
  static const String verifyEndpoint = '${SupabaseConfig.url}/auth/v1/verify';
  static const Duration requestTimeout = Duration(seconds: 25);
  static const int otpCooldownSeconds = 60;

  static final RegExp _emailRegex = RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]{2,}$');
  static final RegExp _phoneLikeRegex = RegExp(r'^[+\d\s\-().]{6,}$');
  static final RegExp _sixDigitOtpRegex = RegExp(r'^\d{6}$');
  static final RegExp _retryAfterRegex = RegExp(
    r'(\d+)\s*(?:seconds?|secs?|s)\b',
    caseSensitive: false,
  );

  static User? get currentUser => _client.auth.currentUser;
  static Session? get currentSession => _client.auth.currentSession;
  static bool get isAuthenticated => currentUser != null;

  static Stream<AuthState> get authStateChanges => _client.auth.onAuthStateChange;

  /// Maximum allowed verification codes per email address within 24 hours.
  static const int maxCodesPerDay = 3;

  /// Trim, lowercase, and validate an email address for email OTP.
  ///
  /// Throws a [FormatException] with a user-friendly message if empty,
  /// phone-formatted, or invalid.
  static String normalizeEmail(String rawInput) {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('Please enter your email address.');
    }

    if (!trimmed.contains('@') && _phoneLikeRegex.hasMatch(trimmed)) {
      throw const FormatException(
        'Phone sign-in is disabled. Please enter your email address (e.g., name@gmail.com).',
      );
    }

    final email = trimmed.toLowerCase();
    if (!_emailRegex.hasMatch(email)) {
      throw const FormatException(
        'Please enter a valid email address (e.g., name@gmail.com).',
      );
    }
    return email;
  }

  /// Check whether an email address is allowed to receive a verification code today.
  static Future<OtpRateLimitResult> checkOtpRateLimit(String email) async {
    final cleanEmail = email.trim().toLowerCase();
    if (cleanEmail.isEmpty) {
      return const OtpRateLimitResult(
        isAllowed: false,
        remainingAttempts: 0,
        errorMessage: 'Please enter a valid email address.',
      );
    }

    final prefs = await SharedPreferences.getInstance();
    final key = 'otp_log_$cleanEmail';
    final existingJson = prefs.getString(key);

    List<int> timestamps = [];
    if (existingJson != null) {
      try {
        final decoded = jsonDecode(existingJson) as List<dynamic>;
        timestamps = decoded.map((e) => e as int).toList();
      } catch (_) {
        timestamps = [];
      }
    }

    // Filter to last 24 hours
    final now = DateTime.now().millisecondsSinceEpoch;
    final cutoff = now - (24 * 60 * 60 * 1000);
    timestamps = timestamps.where((ts) => ts > cutoff).toList();

    if (timestamps.length >= maxCodesPerDay) {
      return OtpRateLimitResult(
        isAllowed: false,
        remainingAttempts: 0,
        errorMessage:
            'Security Limit: This email address has already received $maxCodesPerDay verification codes in the last 24 hours. Please wait before requesting another.',
        normalizedEmail: cleanEmail,
      );
    }

    final remaining = maxCodesPerDay - timestamps.length;
    return OtpRateLimitResult(
      isAllowed: true,
      remainingAttempts: remaining,
      normalizedEmail: cleanEmail,
    );
  }

  /// Record an OTP dispatch attempt for rate limiting.
  static Future<void> _recordOtpDispatch(String email) async {
    final cleanEmail = email.trim().toLowerCase();
    final prefs = await SharedPreferences.getInstance();
    final key = 'otp_log_$cleanEmail';
    final existingJson = prefs.getString(key);

    List<int> timestamps = [];
    if (existingJson != null) {
      try {
        final decoded = jsonDecode(existingJson) as List<dynamic>;
        timestamps = decoded.map((e) => e as int).toList();
      } catch (_) {
        timestamps = [];
      }
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    final cutoff = now - (24 * 60 * 60 * 1000);
    timestamps = timestamps.where((ts) => ts > cutoff).toList();
    timestamps.add(now);

    await prefs.setString(key, jsonEncode(timestamps));
  }

  /// Send a 6-digit verification code via Email with rate limiting (max 3/day).
  ///
  /// `emailRedirectTo` is intentionally omitted so Supabase uses the 6-digit
  /// `{{ .Token }}` email template instead of forcing a browser redirect URL.
  static Future<OtpRateLimitResult> sendVerificationCode({
    required String email,
  }) async {
    final normalizedEmail = normalizeEmail(email);

    final rateLimit = await checkOtpRateLimit(normalizedEmail);
    if (!rateLimit.isAllowed) {
      return rateLimit;
    }

    if (kDebugMode) {
      debugPrint(
        '[AuthOTP] Requesting email OTP uri=$otpEndpoint target=$normalizedEmail',
      );
    }

    await _client.auth
        .signInWithOtp(
          email: normalizedEmail,
          shouldCreateUser: true,
        )
        .timeout(requestTimeout);

    await _recordOtpDispatch(normalizedEmail);

    final remainingAfterDispatch =
        (rateLimit.remainingAttempts - 1).clamp(0, maxCodesPerDay);
    return OtpRateLimitResult(
      isAllowed: true,
      remainingAttempts: remainingAfterDispatch,
      normalizedEmail: normalizedEmail,
    );
  }

  /// Verify 6-digit OTP code sent to Email.
  static Future<AuthResponse> verifyOtpCode({
    required String email,
    required String token,
  }) async {
    final normalizedEmail = normalizeEmail(email);
    final cleanToken = token.trim();

    if (!_sixDigitOtpRegex.hasMatch(cleanToken)) {
      throw const FormatException(
        'Please enter the complete 6-digit verification code.',
      );
    }

    if (kDebugMode) {
      debugPrint(
        '[AuthOTP] Verifying email OTP uri=$verifyEndpoint target=$normalizedEmail',
      );
    }

    return await _client.auth
        .verifyOTP(
          email: normalizedEmail,
          token: cleanToken,
          type: OtpType.email,
        )
        .timeout(requestTimeout);
  }

  /// Detect browser/network transport failures without importing `dart:io`.
  static bool isNetworkError(Object error) {
    if (error is ClientException ||
        error is AuthRetryableFetchException ||
        error is TimeoutException) {
      return true;
    }

    final text = error.toString().toLowerCase();
    return text.contains('failed to fetch') ||
        text.contains('clientexception') ||
        text.contains('socketexception') ||
        text.contains('xmlhttprequest') ||
        text.contains('network error') ||
        text.contains('network request failed') ||
        text.contains('connection refused') ||
        text.contains('connection reset') ||
        text.contains('connection closed') ||
        text.contains('failed host lookup') ||
        text.contains('handshakeexception');
  }

  /// User-friendly message for `Failed to fetch` and connectivity failures.
  static String networkErrorMessage() {
    return 'Unable to reach the verification service. Please check your internet connection or disable any ad blocker or VPN that may be blocking requests, then try again.';
  }

  /// Extract a cooldown duration in seconds from a rate-limit [AuthException].
  static int? cooldownFromAuthException(AuthException error) {
    final code = error.code?.toLowerCase() ?? '';
    final msg = error.message.toLowerCase();
    final isRateLimited = error.statusCode == '429' ||
        code.contains('rate_limit') ||
        msg.contains('rate limit') ||
        msg.contains('for security purposes');
    if (!isRateLimited) return null;

    final match = _retryAfterRegex.firstMatch(error.message);
    if (match != null) {
      final parsed = int.tryParse(match.group(1) ?? '');
      if (parsed != null && parsed > 0) {
        return parsed.clamp(5, 300);
      }
    }
    return otpCooldownSeconds;
  }

  /// Map a Supabase [AuthException] to an actionable user-facing message.
  static String mapAuthException(
    AuthException error, {
    bool isVerify = false,
  }) {
    final code = error.code?.toLowerCase() ?? '';
    final msg = error.message.toLowerCase();

    if (isNetworkError(error) || msg.contains('failed to fetch')) {
      return networkErrorMessage();
    }

    if (code == 'email_provider_disabled') {
      return 'Email sign-in is currently disabled. Please contact store support.';
    }

    if (error.statusCode == '429' ||
        code.contains('rate_limit') ||
        msg.contains('rate limit') ||
        msg.contains('for security purposes')) {
      final waitSeconds = cooldownFromAuthException(error);
      if (waitSeconds != null) {
        return 'Too many verification requests. Please wait $waitSeconds seconds before trying again.';
      }
      return 'Too many verification requests. Please wait a moment before trying again.';
    }

    if (isVerify &&
        (code == 'otp_expired' ||
            code == 'otp_disabled' ||
            msg.contains('expired') ||
            msg.contains('invalid'))) {
      return 'Invalid or expired 6-digit code. Please check the code or request a new one.';
    }

    return error.message;
  }

  /// Register a new customer with email and password
  static Future<AuthResponse> signUp({
    required String email,
    required String password,
    required String name,
    String? phone,
  }) async {
    final response = await _client.auth.signUp(
      email: email.trim(),
      password: password,
      data: {
        'name': name.trim(),
        'phone': phone?.trim() ?? '',
      },
    );
    return response;
  }

  /// Sign in with email and password
  static Future<AuthResponse> signIn({
    required String email,
    required String password,
  }) async {
    final response = await _client.auth.signInWithPassword(
      email: email.trim(),
      password: password,
    );
    return response;
  }

  /// Sign out
  static Future<void> signOut() async {
    await _client.auth.signOut();
  }

  /// Request password recovery email
  static Future<void> resetPassword(String email) async {
    await _client.auth.resetPasswordForEmail(email.trim());
  }

  /// Fetch user profile from public.profiles
  static Future<Map<String, dynamic>?> fetchProfile() async {
    final user = currentUser;
    if (user == null) return null;

    final data = await _client
        .from('profiles')
        .select('*')
        .eq('id', user.id)
        .maybeSingle();

    return data;
  }

  /// Check if the currently logged in user is an administrator
  static Future<bool> isCurrentUserAdmin() async {
    final profile = await fetchProfile();
    if (profile == null) return false;
    return profile['role'] == 'admin';
  }
}
