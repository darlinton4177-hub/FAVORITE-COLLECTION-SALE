import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' show ClientException;
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../config/store_config.dart';
import '../../services/auth_service.dart';
import '../home_screen.dart';

class AuthScreen extends StatefulWidget {
  final bool initialIsSignUp;
  final bool isMandatoryGate;
  const AuthScreen({
    super.key,
    this.initialIsSignUp = false,
    this.isMandatoryGate = false,
  });

  @override
  State<AuthScreen> createState() => _AuthScreenState();
}

class _AuthScreenState extends State<AuthScreen> {
  final _formKey = GlobalKey<FormState>();

  // Text Controllers
  final _emailController = TextEditingController();
  final _otpCodeController = TextEditingController();

  // State
  bool _isLoading = false;
  String? _errorMessage;
  String? _successMessage;

  // OTP State
  bool _isCodeSent = false;
  String? _sentEmail;
  int _remainingDailyAttempts = AuthService.maxCodesPerDay;

  // Resend cooldown timer
  Timer? _cooldownTimer;
  int _cooldownSeconds = 0;

  @override
  void dispose() {
    _cooldownTimer?.cancel();
    _emailController.dispose();
    _otpCodeController.dispose();
    super.dispose();
  }

  void _startCooldown([int seconds = AuthService.otpCooldownSeconds]) {
    _cooldownTimer?.cancel();
    if (!mounted) return;
    setState(() => _cooldownSeconds = seconds);

    _cooldownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_cooldownSeconds <= 1) {
        timer.cancel();
        setState(() => _cooldownSeconds = 0);
      } else {
        setState(() => _cooldownSeconds -= 1);
      }
    });
  }

  void _onSuccess() {
    _cooldownTimer?.cancel();
    if (widget.isMandatoryGate) {
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(builder: (_) => const HomeScreen()),
      );
    } else {
      Navigator.of(context).pop(true);
    }
  }

  void _logOtpError(
    String kind,
    String uri, {
    String? status,
    String? code,
    String? message,
  }) {
    if (!kDebugMode) return;
    debugPrint(
      '[AuthOTP] $kind uri=$uri status=${status ?? 'none'} '
      'code=${code ?? 'none'} message=${message ?? ''}',
    );
  }

  Future<void> _runOtpRequest(
    Future<void> Function() action, {
    required String endpoint,
    bool isVerify = false,
  }) async {
    FocusScope.of(context).unfocus();
    setState(() {
      _isLoading = true;
      _errorMessage = null;
      if (!isVerify) _successMessage = null;
    });

    try {
      await action();
    } on FormatException catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = e.message);
    } on AuthRetryableFetchException catch (e) {
      _logOtpError(
        'AuthRetryableFetchException',
        endpoint,
        status: e.statusCode,
        code: e.code,
        message: e.message,
      );
      if (!mounted) return;
      setState(() => _errorMessage = AuthService.networkErrorMessage());
    } on AuthException catch (e) {
      _logOtpError(
        'AuthException',
        endpoint,
        status: e.statusCode,
        code: e.code,
        message: e.message,
      );
      if (!isVerify) {
        final cooldown = AuthService.cooldownFromAuthException(e);
        if (cooldown != null) {
          _startCooldown(cooldown);
        }
      }
      if (!mounted) return;
      setState(
        () => _errorMessage = AuthService.mapAuthException(e, isVerify: isVerify),
      );
    } on ClientException catch (e) {
      _logOtpError(
        'ClientException',
        (e.uri ?? endpoint).toString(),
        status: 'none',
        message: e.message,
      );
      if (!mounted) return;
      setState(() => _errorMessage = AuthService.networkErrorMessage());
    } on TimeoutException catch (e) {
      _logOtpError(
        'TimeoutException',
        endpoint,
        status: 'timeout',
        message: e.message,
      );
      if (!mounted) return;
      setState(() => _errorMessage = AuthService.networkErrorMessage());
    } catch (e) {
      _logOtpError(
        'Unexpected(${e.runtimeType})',
        endpoint,
        message: e.toString(),
      );
      if (!mounted) return;
      setState(() {
        _errorMessage = AuthService.isNetworkError(e)
            ? AuthService.networkErrorMessage()
            : (isVerify
                ? 'Verification failed. Please check the code and try again.'
                : 'Unable to send verification code right now. Please try again.');
      });
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  /// Send 6-digit verification code to email with normalization, 3/day limit, and cooldown.
  Future<void> _handleSendOtp() async {
    if (_isLoading || _cooldownSeconds > 0) return;

    final rawEmail = _isCodeSent
        ? (_sentEmail ?? _emailController.text)
        : _emailController.text;

    late final String normalizedEmail;
    try {
      normalizedEmail = AuthService.normalizeEmail(rawEmail);
    } on FormatException catch (e) {
      setState(() {
        _errorMessage = e.message;
        _successMessage = null;
      });
      return;
    }

    await _runOtpRequest(
      () async {
        final result = await AuthService.sendVerificationCode(
          email: normalizedEmail,
        );

        if (!mounted) return;

        if (!result.isAllowed) {
          setState(() {
            _remainingDailyAttempts = result.remainingAttempts;
            _errorMessage = result.errorMessage ??
                'Limit reached: Maximum ${AuthService.maxCodesPerDay} verification codes per day.';
          });
          return;
        }

        final target = result.normalizedEmail ?? normalizedEmail;
        final isResend = _isCodeSent;
        setState(() {
          _isCodeSent = true;
          _sentEmail = target;
          _remainingDailyAttempts = result.remainingAttempts;
          _successMessage = isResend
              ? 'A new 6-digit verification code from ${StoreConfig.appName} has been sent to $target. Check your inbox (and spam folder) and enter the code below:'
              : 'A 6-digit verification code from ${StoreConfig.appName} has been sent to $target. Check your inbox (and spam folder) and enter the code below:';
        });
        _startCooldown(AuthService.otpCooldownSeconds);
      },
      endpoint: AuthService.otpEndpoint,
    );
  }

  /// Verify 6-digit OTP code using `OtpType.email`.
  Future<void> _handleVerifyOtp() async {
    if (_isLoading) return;

    final rawEmail = _sentEmail ?? _emailController.text;
    final token = _otpCodeController.text.trim();

    if (!RegExp(r'^\d{6}$').hasMatch(token)) {
      setState(
        () => _errorMessage =
            'Please enter the complete 6-digit verification code.',
      );
      return;
    }

    await _runOtpRequest(
      () async {
        final res = await AuthService.verifyOtpCode(
          email: rawEmail,
          token: token,
        );

        if (!mounted) return;

        if (res.session != null) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Verified and signed in successfully!')),
          );
          _onSuccess();
        } else {
          setState(
            () => _errorMessage = 'Invalid or expired code. Please try again.',
          );
        }
      },
      endpoint: AuthService.verifyEndpoint,
      isVerify: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: !widget.isMandatoryGate,
        title: Text(
          StoreConfig.appName,
          style: const TextStyle(fontWeight: FontWeight.bold),
        ),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
        child: Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Welcome Header
              Center(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: Image.asset(
                    'assets/images/logo.png',
                    width: 64,
                    height: 64,
                    fit: BoxFit.cover,
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Text(
                'Welcome to ${StoreConfig.appName}',
                textAlign: TextAlign.center,
                style: theme.textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'Enter your email address to receive a 6-digit verification code from Favorite Collection.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13,
                  color: isDark ? Colors.white60 : Colors.black54,
                ),
              ),
              const SizedBox(height: 24),

              // Error Banner
              if (_errorMessage != null)
                Container(
                  padding: const EdgeInsets.all(12),
                  margin: const EdgeInsets.only(bottom: 16),
                  decoration: BoxDecoration(
                    color: Colors.red.shade50,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.red.shade200),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.error_outline, color: Colors.red, size: 20),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _errorMessage!,
                          style: const TextStyle(color: Colors.red, fontSize: 13),
                        ),
                      ),
                    ],
                  ),
                ),

              // Success Banner
              if (_successMessage != null)
                Container(
                  padding: const EdgeInsets.all(12),
                  margin: const EdgeInsets.only(bottom: 16),
                  decoration: BoxDecoration(
                    color: Colors.green.shade50,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.green.shade200),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.check_circle_outline, color: Colors.green, size: 20),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _successMessage!,
                          style: const TextStyle(color: Colors.green, fontSize: 13),
                        ),
                      ),
                    ],
                  ),
                ),

              // Step 1: Email Input
              if (!_isCodeSent) ...[
                TextFormField(
                  controller: _emailController,
                  enabled: !_isLoading,
                  keyboardType: TextInputType.emailAddress,
                  autofillHints: const [AutofillHints.email],
                  textInputAction: TextInputAction.done,
                  onFieldSubmitted: (_) => _handleSendOtp(),
                  decoration: const InputDecoration(
                    labelText: 'Email Address',
                    hintText: 'name@gmail.com',
                    prefixIcon: Icon(Icons.email_outlined),
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    const Icon(Icons.shield_outlined, size: 14, color: Colors.grey),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        'Security Rule: Maximum ${AuthService.maxCodesPerDay} verification codes per email per day.',
                        style: TextStyle(
                          fontSize: 11,
                          color: isDark ? Colors.white38 : Colors.grey.shade600,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 24),
                ElevatedButton(
                  onPressed: (_isLoading || _cooldownSeconds > 0)
                      ? null
                      : _handleSendOtp,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: StoreConfig.primaryColor,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  child: _isLoading
                      ? const SizedBox(
                          height: 20,
                          width: 20,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                        )
                      : Text(
                          _cooldownSeconds > 0
                              ? 'Resend available in ${_cooldownSeconds}s'
                              : 'Send Verification Code',
                          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                        ),
                ),
              ] else ...[
                // Step 2: 6-digit Code Entry
                TextFormField(
                  controller: _otpCodeController,
                  enabled: !_isLoading,
                  keyboardType: TextInputType.number,
                  textInputAction: TextInputAction.done,
                  autofillHints: const [AutofillHints.oneTimeCode],
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  maxLength: 6,
                  textAlign: TextAlign.center,
                  onFieldSubmitted: (_) => _handleVerifyOtp(),
                  style: const TextStyle(
                    fontSize: 26,
                    letterSpacing: 8,
                    fontWeight: FontWeight.bold,
                  ),
                  decoration: const InputDecoration(
                    labelText: '6-Digit Verification Code',
                    hintText: '••••••',
                    counterText: '',
                    prefixIcon: Icon(Icons.key_rounded),
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 6),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'Codes left today: $_remainingDailyAttempts / ${AuthService.maxCodesPerDay}',
                      style: TextStyle(
                        fontSize: 11,
                        color: isDark ? Colors.white38 : Colors.grey.shade600,
                      ),
                    ),
                    TextButton(
                      onPressed: _isLoading
                          ? null
                          : () {
                              setState(() {
                                _isCodeSent = false;
                                _sentEmail = null;
                                _otpCodeController.clear();
                                _errorMessage = null;
                                _successMessage = null;
                              });
                            },
                      child: const Text('Change Email', style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ),
                const SizedBox(height: 20),
                ElevatedButton(
                  onPressed: _isLoading ? null : _handleVerifyOtp,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: StoreConfig.primaryColor,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  child: _isLoading
                      ? const SizedBox(
                          height: 20,
                          width: 20,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                        )
                      : const Text(
                          'Verify & Enter Store',
                          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                        ),
                ),
                const SizedBox(height: 8),
                TextButton(
                  onPressed: (_isLoading ||
                          _cooldownSeconds > 0 ||
                          _remainingDailyAttempts <= 0)
                      ? null
                      : _handleSendOtp,
                  child: Text(
                    _remainingDailyAttempts <= 0
                        ? 'Daily code limit reached'
                        : (_cooldownSeconds > 0
                            ? 'Resend code in ${_cooldownSeconds}s'
                            : 'Resend Verification Code'),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
