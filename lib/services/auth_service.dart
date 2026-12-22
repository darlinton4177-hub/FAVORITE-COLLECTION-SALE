import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' show ClientException;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../config/supabase_config.dart';

class NormalizedOtpIdentifier {
  final String value;
  final bool isEmail;

  const NormalizedOtpIdentifier({
    required this.value,
    required this.isEmail,
  });
}

class OtpRateLimitResult {
  final bool isAllowed;
  final int remainingAttempts;
  final String? errorMessage;
  final String? normalizedIdentifier;
  final bool? isEmail;

  const OtpRateLimitResult({
    required this.isAllowed,
    required this.remainingAttempts,
    this.errorMessage,
    this.normalizedIdentifier,
    this.isEmail,
  });
}

class AuthService {
  static final SupabaseClient _client = Supabase.instance.client;

  static const String otpEndpoint = '${SupabaseConfig.url}/auth/v1/otp';
  static const String verifyEndpoint = '${SupabaseConfig.url}/auth/v1/verify';
  static const Duration requestTimeout = Duration(seconds: 25);
  static const int otpCooldownSeconds = 60;

  static final RegExp _emailRegex = RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]{2,}$');
  static final RegExp _phoneStripRegex = RegExp(r'[\s\-().]');
  static final RegExp _digitsOnlyRegex = RegExp(r'^\d+$');
  static final RegExp _nigerianWithCountryNoPlusRegex = RegExp(r'^234\d{10}$');
  static final RegExp _e164Regex = RegExp(r'^\+[1-9]\d{7,14}$');
  static final RegExp _sixDigitOtpRegex = RegExp(r'^\d{6}$');
  static final RegExp _retryAfterRegex = RegExp(
    r'(\d+)\s*(?:seconds?|secs?|s)\b',
    caseSensitive: false,
  );

  static User? get currentUser => _client.auth.currentUser;
  static Session? get currentSession => _client.auth.currentSession;
  static bool get isAuthenticated => currentUser != null;

  static Stream<AuthState> get authStateChanges => _client.auth.onAuthStateChange;

  /// Maximum allowed verification codes per identifier (email or phone) within 24 hours.
  static const int maxCodesPerDay = 3;

  /// Trim, classify, normalize, and validate an email or phone OTP identifier.
  ///
  /// - Contains `@`: treated as email OTP and lowercased.
  /// - Otherwise: treated as phone OTP. Local Nigerian numbers starting with `0`
  ///   (e.g. `09055230337`) are normalized to E.164 (`+2349055230337`).
  ///
  /// Throws a [FormatException] with a user-friendly message if invalid.
  static NormalizedOtpIdentifier normalizeOtpIdentifier(String rawInput) {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) {
      throw const FormatException(
        'Please enter your email address or phone number.',
      );
    }

    if (trimmed.contains('@')) {
      final email = trimmed.toLowerCase();
      if (!_emailRegex.hasMatch(email)) {
        throw const FormatException(
          'Please enter a valid email address (e.g., name@example.com).',
        );
      }
      return NormalizedOtpIdentifier(value: email, isEmail: true);
    }

    final compact = trimmed.replaceAll(_phoneStripRegex, '');
    if (compact.isEmpty) {
      throw const FormatException(
        'Please enter a valid email address or phone number.',
      );
    }

    String phone;
    if (compact.startsWith('00')) {
      final rest = compact.substring(2);
      if (!_digitsOnlyRegex.hasMatch(rest)) {
        throw const FormatException(
          'Please enter a valid phone number (e.g., 09055230337 or +2349055230337).',
        );
      }
      phone = '+$rest';
    } else if (compact.startsWith('0')) {
      if (!_digitsOnlyRegex.hasMatch(compact) || compact.length != 11) {
        throw const FormatException(
          'Please enter a valid 11-digit Nigerian phone number (e.g., 09055230337) or include your country code (e.g., +2349055230337).',
        );
      }
      phone = '+234${compact.substring(1)}';
    } else if (_nigerianWithCountryNoPlusRegex.hasMatch(compact)) {
      phone = '+$compact';
    } else if (compact.startsWith('+')) {
      phone = compact;
    } else {
      throw const FormatException(
        'Please enter a valid email address or phone number (e.g., 09055230337 or +2349055230337).',
      );
    }

    if (phone.startsWith('+2340')) {
      throw const FormatException(
        'Remove the leading 0 after +234 (e.g., +2349055230337).',
      );
    }

    if (!_e164Regex.hasMatch(phone)) {
      throw const FormatException(
        'Please enter a valid phone number in E.164 format (e.g., +2349055230337).',
      );
    }

    return NormalizedOtpIdentifier(value: phone, isEmail: false);
  }

  /// Check whether an email or phone is allowed to receive a verification code today.
  static Future<OtpRateLimitResult> checkOtpRateLimit(
    String identifier, {
    bool? isEmail,
  }) async {
    final cleanId = identifier.trim().toLowerCase();
    if (cleanId.isEmpty) {
      return const OtpRateLimitResult(
        isAllowed: false,
        remainingAttempts: 0,
        errorMessage: 'Please enter a valid email or phone number.',
      );
    }

    final prefs = await SharedPreferences.getInstance();
    final key = 'otp_log_$cleanId';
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
      final targetLabel = isEmail == null
          ? 'email or phone number'
          : (isEmail ? 'email address' : 'phone number');
      return OtpRateLimitResult(
        isAllowed: false,
        remainingAttempts: 0,
        errorMessage:
            'Security Limit: This $targetLabel has already received $maxCodesPerDay verification codes in the last 24 hours. Please wait before requesting another.',
        normalizedIdentifier: identifier.trim(),
        isEmail: isEmail,
      );
    }

    final remaining = maxCodesPerDay - timestamps.length;
    return OtpRateLimitResult(
      isAllowed: true,
      remainingAttempts: remaining,
      normalizedIdentifier: identifier.trim(),
      isEmail: isEmail,
    );
  }

  /// Record an OTP dispatch attempt for rate limiting.
  static Future<void> _recordOtpDispatch(String identifier) async {
    final cleanId = identifier.trim().toLowerCase();
    final prefs = await SharedPreferences.getInstance();
    final key = 'otp_log_$cleanId';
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

  /// Send a 6-digit verification code via Email or Phone with rate limiting (max 3/day).
  ///
  /// For email OTP, `emailRedirectTo` is intentionally omitted so Supabase uses
  /// the 6-digit `{{ .Token }}` email template instead of forcing a browser redirect URL.
  static Future<OtpRateLimitResult> sendVerificationCode({
    required String identifier,
    bool? isEmail,
  }) async {
    final normalized = normalizeOtpIdentifier(identifier);

    final rateLimit = await checkOtpRateLimit(
      normalized.value,
      isEmail: normalized.isEmail,
    );
    if (!rateLimit.isAllowed) {
      return rateLimit;
    }

    if (kDebugMode) {
      final channel = normalized.isEmail ? 'email' : 'phone';
      debugPrint(
        '[AuthOTP] Requesting $channel OTP uri=$otpEndpoint target=${normalized.value}',
      );
    }

    if (normalized.isEmail) {
      await _client.auth
          .signInWithOtp(
            email: normalized.value,
            shouldCreateUser: true,
          )
          .timeout(requestTimeout);
    } else {
      await _client.auth
          .signInWithOtp(
            phone: normalized.value,
            shouldCreateUser: true,
          )
          .timeout(requestTimeout);
    }

    // Record the successful dispatch using the canonical normalized identifier.
    await _recordOtpDispatch(normalized.value);

    final remainingAfterDispatch =
        (rateLimit.remainingAttempts - 1).clamp(0, maxCodesPerDay);
    return OtpRateLimitResult(
      isAllowed: true,
      remainingAttempts: remainingAfterDispatch,
      normalizedIdentifier: normalized.value,
      isEmail: normalized.isEmail,
    );
  }

  /// Verify 6-digit OTP code sent to Email or Phone.
  static Future<AuthResponse> verifyOtpCode({
    required String identifier,
    required String token,
    bool? isEmail,
  }) async {
    final normalized = normalizeOtpIdentifier(identifier);
    final cleanToken = token.trim();

    if (!_sixDigitOtpRegex.hasMatch(cleanToken)) {
      throw const FormatException(
        'Please enter the complete 6-digit verification code.',
      );
    }

    if (kDebugMode) {
      final channel = normalized.isEmail ? 'email' : 'sms';
      debugPrint(
        '[AuthOTP] Verifying $channel OTP uri=$verifyEndpoint target=${normalized.value}',
      );
    }

    if (normalized.isEmail) {
      return await _client.auth
          .verifyOTP(
            email: normalized.value,
            token: cleanToken,
            type: OtpType.email,
          )
          .timeout(requestTimeout);
    } else {
      return await _client.auth
          .verifyOTP(
            phone: normalized.value,
            token: cleanToken,
            type: OtpType.sms,
          )
          .timeout(requestTimeout);
    }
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
  static String networkErrorMessage({required bool isPhone}) {
    if (isPhone) {
      return 'Unable to reach the verification service. Please check your internet connection, disable any ad blocker or VPN, and confirm that an SMS provider is configured in Supabase.';
    }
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
    required bool isPhone,
    bool isVerify = false,
  }) {
    final code = error.code?.toLowerCase() ?? '';
    final msg = error.message.toLowerCase();

    if (isNetworkError(error) || msg.contains('failed to fetch')) {
      return networkErrorMessage(isPhone: isPhone);
    }

    if (code == 'phone_provider_disabled' ||
        msg.contains('unsupported phone provider') ||
        msg.contains('phone logins are disabled')) {
      return 'Phone SMS sign-in is not enabled yet. Please sign in with your email address, or enable an SMS provider in Supabase Authentication settings.';
    }

    if (code == 'email_provider_disabled') {
      return 'Email sign-in is currently disabled. Please contact store support.';
    }

    if (code == 'sms_send_failed' || msg.contains('error sending sms')) {
      return 'Could not send the SMS verification code. Please check the phone number and SMS provider configuration, or try signing in with email.';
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

    if (code == 'validation_failed' ||
        msg.contains('invalid phone') ||
        msg.contains('unable to validate phone')) {
      return 'Please enter a valid phone number in international format (e.g., 09055230337 or +2349055230337).';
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
