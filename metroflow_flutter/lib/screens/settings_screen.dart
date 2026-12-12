import 'dart:io';

import 'package:dio/dio.dart' show Response;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:image_picker/image_picker.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import '../models/business_profile.dart';
import '../models/kyc_status.dart';
import '../models/subscription.dart';
import '../providers/auth_provider.dart';
import '../providers/theme_provider.dart';
import '../providers/user_profile_provider.dart';
import '../services/api.dart';
import '../services/app_update_service.dart';
import '../services/biometrics.dart';
import '../theme/app_theme.dart';
import '../utils/app_timezone.dart';
import '../utils/app_toast.dart';
import '../utils/timezone_data.dart';
import '../widgets/avatar_with_initials.dart';
import '../widgets/app_tour.dart';
import '../widgets/password_policy.dart';
import '../widgets/pin_input_boxes.dart';
import 'webview_screen.dart';

const _businessIndustries = [
  'Technology',
  'Healthcare',
  'Finance',
  'Education',
  'Retail',
  'Manufacturing',
  'Agriculture',
  'Energy',
  'Transportation',
  'Telecommunications',
  'Media & Entertainment',
  'Real Estate',
  'Construction',
  'Hospitality',
  'Professional Services',
  'E-commerce',
  'Fintech',
  'Healthtech',
  'Edtech',
  'Logistics',
  'Marketing',
  'Consulting',
  'Legal Services',
  'Accounting',
  'Insurance',
  'Banking',
  'Gaming',
  'Fashion',
  'Food & Beverage',
  'Tourism',
  'Art & Design',
  'Software Development',
  'Cybersecurity',
  'Cloud Computing',
  'Artificial Intelligence',
  'Data Science',
  'Blockchain',
  'Renewable Energy',
  'Environmental Services',
  'Oil & Gas',
  'Restaurants',
  'Hotels',
  'Courier',
  'Delivery',
  'Project Management',
  'Payment Processing',
  'Inventory Management',
  'Human Resources',
  'IT Services',
];

class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key, this.title = 'Settings'});

  final String title;

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  final _nameController = TextEditingController();
  final _contactController = TextEditingController();
  final _industrySearchController = TextEditingController();
  final _otpController = TextEditingController();
  final _otpToggleOtpController = TextEditingController();
  final _pinController = TextEditingController();
  final _newPinController = TextEditingController();

  BusinessProfile? _settings;
  Subscription? _subscription;
  KycStatus? _kycStatus;
  bool _isLoading = true;
  bool _isSaving = false;

  /// ANDROID MULTI-TRIGGER FIX: in-flight guard for the biometric switch.
  /// `_isSaving` disables the Switch only after the rebuild — two taps in
  /// the same frame re-entered `_handleBiometricToggle` and stacked a second
  /// local_auth prompt on the first (a failed match then re-ran
  /// authenticate() twice). Cleared in a finally so EVERY exit path resets.
  bool _authInFlight = false;

  bool _biometricsEnabled = false;
  bool _biometricsAvailable = false;
  bool _hasBiometricHardware = false;
  bool _deviceCredentialSupported = false;
  String _editIndustry = '';
  String _otpPreference = 'email';
  bool _otpEnabled = true;
  bool _pinCreated = false;
  String? _contactType;

  // OTP-for-transactions toggle: flipping the switch requires an OTP
  // confirmation before the change is applied (backend-enforced too).
  bool? _otpToggleTarget;

  // Sign-in & Security (GET /auth/me, cached in auth_provider)
  String? _authProvider;
  bool? _hasPassword;
  bool _isSecurityLoading = true;
  bool _isPasswordBusy = false;

  // Business timezone (GET/PUT /settings.timezone, cached in AppTimezone)
  bool _isSavingTimezone = false;
  bool _isSavingTimeFormat = false;
  bool _isUploadingAvatar = false;

  @override
  void initState() {
    super.initState();
    _fetchData();
    _checkBiometricAvailability();
    _loadSignInSecurity();
    _loadAppVersion();
  }

  /// Current app version shown under "Check for Updates".
  String? _appVersionLabel;

  Future<void> _loadAppVersion() async {
    try {
      final pkg = await PackageInfo.fromPlatform();
      if (!mounted) return;
      setState(() {
        _appVersionLabel =
            'App version ${pkg.version} (build ${pkg.buildNumber})';
      });
    } catch (_) {
      // PackageInfo should never fail in practice; keep the row generic.
    }
  }

  @override
  void dispose() {
    _nameController.dispose();
    _contactController.dispose();
    _industrySearchController.dispose();
    _otpController.dispose();
    _otpToggleOtpController.dispose();
    _pinController.dispose();
    _newPinController.dispose();
    super.dispose();
  }

  Future<void> _checkBiometricAvailability() async {
    final hasHardware = await BiometricService.hasHardware();
    final enrolled = await BiometricService.isEnrolled();
    final enabled = await BiometricService.isEnabled();
    // Device PIN/pattern counts too (device-credential fallback) — low-end
    // phones without fingerprint hardware can still use biometric unlock.
    final deviceSupported = await BiometricService.isDeviceSupported();
    if (!mounted) return;
    setState(() {
      _hasBiometricHardware = hasHardware;
      _biometricsAvailable = enrolled;
      _deviceCredentialSupported = deviceSupported && !enrolled;
      _biometricsEnabled = enabled;
    });
  }

  Future<void> _fetchData() async {
    final api = ApiService();

    // PER-CALL RESILIENCE: Future.wait used to fail as a unit — one 402/500
    // (e.g. expired subscription) discarded ALL five results and the page
    // rendered stale defaults ("Tier 0", "Free Plan") with no error. Each
    // call now parses independently.
    Response? settingsResponse;
    Response? subscriptionResponse;
    Response? kycResponse;
    Response? otpPrefResponse;
    Response? otpEnabledResponse;
    await Future.wait([
      api.getSettings().then((r) => settingsResponse = r).catchError((_) => null),
      api.getCurrentSubscription().then((r) => subscriptionResponse = r).catchError((_) => null),
      api.getKycStatus().then((r) => kycResponse = r).catchError((_) => null),
      api.getOtpPreference().then((r) => otpPrefResponse = r).catchError((_) => null),
      api.getOtpEnabled().then((r) => otpEnabledResponse = r).catchError((_) => null),
    ]);

    try {
      final settingsData = settingsResponse?.data;
      if (settingsData is Map && settingsData['success'] == true && settingsData['settings'] != null) {
        final profile = BusinessProfile.fromJson(settingsData['settings'] as Map<String, dynamic>);
        _settings = profile;
        _nameController.text = profile.name;
        _editIndustry = profile.industry;
        // Currency is intentionally NOT part of the business profile editor
        // any more: the transfer flow lets the user pick a currency per
        // transaction, so a workspace-wide default here only confused things.
        // The server copy of the business timezone is authoritative — adopt it
        // whenever the settings screen loads, so mobile stays in sync with web.
        final serverTz = (settingsData['settings'] as Map<String, dynamic>)['timezone'];
        if (serverTz is String && serverTz.isNotEmpty && serverTz != AppTimezone.instance.current) {
          AppTimezone.instance.set(serverTz);
          if (mounted) setState(() {});
        }
        // Adopt the server's 12h/24h preference too (single source of truth
        // shared with the webapp).
        final serverTimeFormat = (settingsData['settings'] as Map<String, dynamic>)['time_format'];
        if (serverTimeFormat is String && serverTimeFormat.isNotEmpty) {
          final serverOption =
              serverTimeFormat == '12h' ? TimeFormatOption.h12 : TimeFormatOption.h24;
          if (serverOption != AppTimezone.instance.timeFormat) {
            // Local-only adoption — no server echo needed while loading.
            AppTimezone.instance.setTimeFormat(serverOption, syncToServer: false);
            if (mounted) setState(() {});
          }
        }
        // Adopt the caller's own profile (name/email/avatar/role) so the
        // profile header + chat avatars show the user, not the business.
        final profilePayload = settingsData['profile'];
        if (profilePayload is Map) {
          ref
              .read(userProfileProvider.notifier)
              .adoptServerProfile(Map<String, dynamic>.from(profilePayload));
        }
      }

      final subscriptionData = subscriptionResponse?.data;
      if (subscriptionData is Map && subscriptionData['success'] == true && subscriptionData['subscription'] != null) {
        _subscription = Subscription.fromJson(subscriptionData['subscription'] as Map<String, dynamic>);
      }

      final kycData = kycResponse?.data;
      if (kycData is Map<String, dynamic>) {
        _kycStatus = KycStatus.fromJson(kycData);
      }

      final otpPrefData = otpPrefResponse?.data;
      if (otpPrefData is Map && otpPrefData['success'] == true) {
        _otpPreference = (otpPrefData['preference'] as String?) ?? 'email';
      }

      final otpEnabledData = otpEnabledResponse?.data;
      if (otpEnabledData is Map && otpEnabledData['success'] == true) {
        _otpEnabled = otpEnabledData['otpEnabled'] as bool? ?? true;
        _pinCreated = otpEnabledData['pinCreated'] as bool? ?? false;
      }
    } catch (e) {
      debugPrint('Failed to fetch settings: $e');
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _handleUpdateProfile() async {
    setState(() => _isSaving = true);
    try {
      await ApiService().updateSettings({
        'name': _nameController.text.trim(),
        'industry': _editIndustry,
      });
      AppToast.show('Profile updated successfully', type: AppToastType.success);
      if (mounted) Navigator.of(context).pop();
      await _fetchData();
    } catch (e) {
      debugPrint('Failed: $e');
      // Surface server errors (validation, permissions) instead of failing
      // silently — the user must see WHY the save didn't happen.
      if (mounted) {
        AppToast.show(ApiService.extractErrorMessage(e), type: AppToastType.error);
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  /// PERSONAL profile editor for invited team members (non-admins):
  /// name + phone number + THEIR OWN email. The email change is OTP-gated
  /// (a code goes to the new address; /settings/profile/email/* stages it in
  /// users.temp_email and commits only after verification) — the same flow
  /// the phone change uses. Business-level details stay owner/admin-only.
  Future<void> _showPersonalProfileModal() async {
    String email = ref.read(userProfileProvider).email;
    String phone = '';
    try {
      final me = await ApiService().getMe();
      final data = me.data is Map ? me.data['data'] : null;
      if (data is Map) {
        if ((data['email'] ?? '').toString().isNotEmpty) {
          email = (data['email'] ?? '').toString();
        }
        phone = (data['phoneNumber'] ?? '').toString();
      }
    } catch (_) {
      // Prefill failures must not block editing.
    }
    if (!mounted) return;

    final nameController = TextEditingController(text: ref.read(userProfileProvider).name);
    final phoneController = TextEditingController(text: phone);
    final emailController = TextEditingController(text: email);
    final emailOtpController = TextEditingController();
    bool saving = false;
    bool emailCodeSent = false;
    bool verifyingEmail = false;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, setModalState) => _modalShell(
          title: 'My Profile',
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _fieldLabel('Full Name'),
                TextField(
                  controller: nameController,
                  decoration: const InputDecoration(hintText: 'Your name'),
                ),
                const SizedBox(height: 16),
                _fieldLabel('Email'),
                TextField(
                  controller: emailController,
                  keyboardType: TextInputType.emailAddress,
                  textCapitalization: TextCapitalization.none,
                  decoration: InputDecoration(
                    hintText: 'Your email address',
                    helperText: emailCodeSent
                        ? 'Enter the code sent to your new email to finish'
                        : 'Changed email? We send a verification code first',
                    helperStyle: const TextStyle(fontSize: 11),
                  ),
                ),
                if (emailCodeSent) ...[
                  const SizedBox(height: 12),
                  _fieldLabel('Email Verification Code'),
                  TextField(
                    controller: emailOtpController,
                    keyboardType: TextInputType.number,
                    maxLength: 6,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 20, letterSpacing: 4),
                    decoration: const InputDecoration(hintText: '6-digit code'),
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton(
                    onPressed: verifyingEmail
                        ? null
                        : () async {
                            final otp = emailOtpController.text.trim();
                            if (otp.length != 6) {
                              AppToast.show('Enter the 6-digit code emailed to you',
                                  type: AppToastType.error);
                              return;
                            }
                            setModalState(() => verifyingEmail = true);
                            try {
                              await ApiService().verifyProfileEmailOtp(otp);
                              emailOtpController.clear();
                              emailCodeSent = false;
                              if (sheetContext.mounted) setModalState(() {});
                              AppToast.show('Email updated successfully',
                                  type: AppToastType.success);
                              await _fetchData();
                            } catch (e) {
                              debugPrint('Personal email verify failed: $e');
                              AppToast.show(ApiService.extractErrorMessage(e),
                                  type: AppToastType.error);
                            } finally {
                              setModalState(() => verifyingEmail = false);
                            }
                          },
                    child: verifyingEmail
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('Verify & Update Email'),
                  ),
                ],
                const SizedBox(height: 16),
                _fieldLabel('Phone Number'),
                TextField(
                  controller: phoneController,
                  keyboardType: TextInputType.phone,
                  decoration: const InputDecoration(hintText: 'Phone Number'),
                ),
                const SizedBox(height: 24),
                ElevatedButton(
                  onPressed: saving
                      ? null
                      : () async {
                          final name = nameController.text.trim();
                          if (name.isEmpty) {
                            AppToast.show('Your name is required',
                                type: AppToastType.error);
                            return;
                          }
                          setModalState(() => saving = true);
                          try {
                            await ApiService().saveMyProfile(
                              name: name,
                              phoneNumber: phoneController.text.trim(),
                            );
                            ref
                                .read(userProfileProvider.notifier)
                                .setName(name);
                            AppToast.show('Profile updated successfully',
                                type: AppToastType.success);

                            // EMAIL CHANGE — OTP-gated. Only when the address
                            // actually changed: a code is emailed to the NEW
                            // address and the inline code field appears.
                            final newEmail = emailController.text.trim().toLowerCase();
                            final currentEmail =
                                ref.read(userProfileProvider).email.toLowerCase();
                            if (!emailCodeSent &&
                                newEmail.isNotEmpty &&
                                newEmail != currentEmail) {
                              try {
                                await ApiService().requestProfileEmailOtp(newEmail);
                                emailCodeSent = true;
                                if (sheetContext.mounted) setModalState(() {});
                                AppToast.show(
                                    'Verification code sent to $newEmail — enter it above to finish',
                                    type: AppToastType.success);
                              } catch (e) {
                                debugPrint('Personal email OTP failed: $e');
                                AppToast.show(ApiService.extractErrorMessage(e),
                                    type: AppToastType.error);
                              }
                            } else if (sheetContext.mounted && !emailCodeSent) {
                              Navigator.of(sheetContext).pop();
                            }
                          } catch (e) {
                            debugPrint('Personal profile save failed: $e');
                            AppToast.show(ApiService.extractErrorMessage(e),
                                type: AppToastType.error);
                          } finally {
                            setModalState(() => saving = false);
                          }
                        },
                  child: saving
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child:
                              CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                        )
                      : const Text('Save Changes'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _handleRequestContactUpdate() async {
    final type = _contactType;
    final value = _contactController.text.trim();
    if (type == null || value.isEmpty) {
      AppToast.show('Please enter a valid ${type ?? 'contact'}', type: AppToastType.error);
      return;
    }

    setState(() => _isSaving = true);
    try {
      await ApiService().requestContactUpdateOtp(type, value);
      if (mounted) {
        Navigator.of(context).pop();
        _showOtpModal();
      }
    } catch (e) {
      debugPrint('Failed: $e');
      // Duplicate contact details come back as a 409 with a friendly
      // "already in use" message — show it instead of failing silently.
      if (mounted) {
        AppToast.show(ApiService.extractErrorMessage(e), type: AppToastType.error);
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  Future<void> _handleVerifyContactUpdate() async {
    if (_otpController.text.trim().length != 6) {
      AppToast.show('Please enter a valid 6-digit OTP', type: AppToastType.error);
      return;
    }

    setState(() => _isSaving = true);
    try {
      await ApiService().verifyContactUpdateOtp(_otpController.text.trim());
      _otpController.clear();
      _contactType = null;
      AppToast.show('Contact updated successfully', type: AppToastType.success);
      if (mounted) Navigator.of(context).pop();
      await _fetchData();
    } catch (e) {
      debugPrint('Failed: $e');
      // Show invalid/expired OTP and duplicate-contact errors verbatim.
      if (mounted) {
        AppToast.show(ApiService.extractErrorMessage(e), type: AppToastType.error);
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  Future<void> _handleUpdateOtpPreference(String preference) async {
    setState(() => _otpPreference = preference);
    try {
      await ApiService().updateOtpPreference(preference);
    } catch (e) {
      debugPrint('Failed to update OTP preference: $e');
    }
  }

  String get _currentTimezone => AppTimezone.instance.current;

  String get _currentTimezoneLabel {
    final current = _currentTimezone;
    for (final entry in timezoneData) {
      if (entry['name'] == current) return entry['label'] ?? current;
    }
    return current;
  }

  Future<void> _handleTimezoneSelected(String name) async {
    final previous = _currentTimezone;
    if (name == previous) return;

    // 1) Switch locally (AppTimezone.set also persists to SharedPreferences
    //    under 'business_timezone') — every screen re-renders with the new
    //    timezone immediately.
    setState(() => _isSavingTimezone = true);
    AppTimezone.instance.set(name);
    setState(() {});

    // 2) Persist to the business record via PUT /settings.
    try {
      await ApiService().updateSettings({'timezone': name});
      if (mounted) {
        AppToast.show('Timezone set to $name', type: AppToastType.success);
      }
    } catch (e) {
      debugPrint('Failed to persist timezone: $e');
      // Roll back the local switch so the UI matches the server state.
      AppTimezone.instance.set(previous);
      if (mounted) {
        setState(() {});
        AppToast.show(
          ApiService.extractErrorMessage(e),
          type: AppToastType.error,
        );
      }
    } finally {
      if (mounted) setState(() => _isSavingTimezone = false);
    }
  }

  /// Switch the business time format (12h/24h). Optimistic local switch via
  /// AppTimezone (which also persists to SharedPreferences), then synced to
  /// the server with the same PUT /settings used for the timezone. Rolls back
  /// on failure.
  Future<void> _handleTimeFormatChanged(bool want24h) async {
    final previous = AppTimezone.instance.timeFormat;
    final next = want24h ? TimeFormatOption.h24 : TimeFormatOption.h12;
    if (next == previous) return;

    setState(() => _isSavingTimeFormat = true);
    AppTimezone.instance.setTimeFormat(next);
    setState(() {});

    try {
      await ApiService().updateSettings({
        'time_format': want24h ? '24h' : '12h',
      });
      if (mounted) {
        AppToast.show(
          want24h ? 'Switched to 24-hour clock' : 'Switched to 12-hour clock',
          type: AppToastType.success,
        );
      }
    } catch (e) {
      debugPrint('Failed to persist time format: $e');
      // Roll back so the UI matches the server state.
      AppTimezone.instance.setTimeFormat(previous);
      if (mounted) {
        setState(() {});
        AppToast.show(
          ApiService.extractErrorMessage(e),
          type: AppToastType.error,
        );
      }
    } finally {
      if (mounted) setState(() => _isSavingTimeFormat = false);
    }
  }

  void _showTimezonePicker() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => _TimezonePickerSheet(
        selected: _currentTimezone,
        saving: _isSavingTimezone,
        onSelected: (name) {
          Navigator.of(context).pop();
          _handleTimezoneSelected(name);
        },
      ),
    );
  }

  /// Tapping the switch opens the OTP confirmation sheet — the change is
  /// only applied after the OTP is verified (the backend rejects the
  /// toggle without a valid OTP, so both ends stay in sync).
  Future<void> _handleToggleOtp(bool enabled) async {
    _otpToggleOtpController.clear();
    setState(() => _otpToggleTarget = enabled);
    _showOtpToggleSheet();
  }

  void _showOtpToggleSheet() {
    final colors = AppTheme.colors;
    final enabledTarget = _otpToggleTarget ?? true;
    bool sheetBusy = false;
    bool otpSent = false;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, setSheetState) => _modalShell(
          title: enabledTarget ? 'Enable OTP for Transfers' : 'Disable OTP for Transfers',
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                enabledTarget
                    ? 'For your security, confirm this change with an OTP before OTP verification is turned on for all transfers.'
                    : 'For your security, confirm this change with an OTP before OTP verification is turned off for transfers.',
                style: TextStyle(fontSize: 13.5, height: 1.45, color: colors.textSecondary),
              ),
              const SizedBox(height: 16),
              if (!otpSent) ...[
                ElevatedButton(
                  onPressed: sheetBusy
                      ? null
                      : () async {
                          setSheetState(() => sheetBusy = true);
                          try {
                            await ApiService().sendOtpToggleOtp();
                            setSheetState(() => otpSent = true);
                            AppToast.show('OTP sent successfully', type: AppToastType.success);
                          } catch (e) {
                            debugPrint('Failed to send OTP-toggle OTP: $e');
                            AppToast.show(ApiService.extractErrorMessage(e), type: AppToastType.error);
                          } finally {
                            if (sheetContext.mounted) setSheetState(() => sheetBusy = false);
                          }
                        },
                  child: sheetBusy
                      ? const SizedBox(height: 20, width: 20, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                      : const Text('Send OTP'),
                ),
              ] else ...[
                _fieldLabel('Enter 6-digit OTP'),
                TextField(
                  controller: _otpToggleOtpController,
                  decoration: const InputDecoration(hintText: 'OTP'),
                  keyboardType: TextInputType.number,
                  maxLength: 6,
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 24),
                ),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: sheetBusy
                        ? null
                        : () async {
                            setSheetState(() => sheetBusy = true);
                            try {
                              await ApiService().sendOtpToggleOtp();
                              AppToast.show('OTP sent successfully', type: AppToastType.success);
                            } catch (e) {
                              debugPrint('Failed to resend OTP-toggle OTP: $e');
                              AppToast.show(ApiService.extractErrorMessage(e), type: AppToastType.error);
                            } finally {
                              if (sheetContext.mounted) setSheetState(() => sheetBusy = false);
                            }
                          },
                    child: const Text('Resend OTP'),
                  ),
                ),
                const SizedBox(height: 8),
                ElevatedButton(
                  onPressed: sheetBusy
                      ? null
                      : () async {
                          final otp = _otpToggleOtpController.text.trim();
                          if (otp.length != 6) {
                            AppToast.show('Please enter the 6-digit OTP');
                            return;
                          }
                          setSheetState(() => sheetBusy = true);
                          try {
                            await ApiService().updateOtpEnabled(enabledTarget, otp: otp);
                            if (mounted) {
                              setState(() => _otpEnabled = enabledTarget);
                            }
                            AppToast.show(
                              enabledTarget ? 'OTP verification enabled' : 'OTP verification disabled',
                              type: AppToastType.success,
                            );
                            if (sheetContext.mounted) Navigator.of(sheetContext).pop();
                          } catch (e) {
                            debugPrint('Failed to toggle OTP: $e');
                            AppToast.show(ApiService.extractErrorMessage(e), type: AppToastType.error);
                          } finally {
                            if (sheetContext.mounted) setSheetState(() => sheetBusy = false);
                          }
                        },
                  child: sheetBusy
                      ? const SizedBox(height: 20, width: 20, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                      : const Text('Confirm Change'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _handleCreatePin() async {
    final pin = _pinController.text.trim();
    if (pin.length != 4) {
      AppToast.show('Please enter a 4-digit PIN');
      return;
    }

    setState(() => _isSaving = true);
    try {
      await ApiService().createPin(pin);
      setState(() => _pinCreated = true);
      AppToast.show('PIN created successfully', type: AppToastType.success);
      if (mounted) Navigator.of(context).pop();
      _pinController.clear();
    } catch (e) {
      debugPrint('Failed to create PIN: $e');
      AppToast.show(ApiService.extractErrorMessage(e), type: AppToastType.error);
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  Future<void> _handleSendPinUpdateOtp() async {
    setState(() => _isSaving = true);
    try {
      await ApiService().sendPinUpdateOtp();
      AppToast.show('OTP sent successfully', type: AppToastType.success);
    } catch (e) {
      debugPrint('Failed to send PIN update OTP: $e');
      AppToast.show(ApiService.extractErrorMessage(e), type: AppToastType.error);
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  Future<void> _handleUpdatePin() async {
    final newPin = _newPinController.text.trim();
    final otp = _otpController.text.trim();

    if (newPin.length != 4) {
      AppToast.show('Please enter a 4-digit new PIN');
      return;
    }
    if (otp.length != 6) {
      AppToast.show('Please enter a 6-digit OTP');
      return;
    }

    setState(() => _isSaving = true);
    try {
      await ApiService().updatePin(newPin, otp);
      AppToast.show('PIN updated successfully', type: AppToastType.success);
      if (mounted) Navigator.of(context).pop();
      _newPinController.clear();
      _otpController.clear();
    } catch (e) {
      debugPrint('Failed to update PIN: $e');
      AppToast.show(ApiService.extractErrorMessage(e), type: AppToastType.error);
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  Future<void> _handleBiometricToggle(bool value) async {
    if (_authInFlight) return; // already running — never re-enter authenticate()
    _authInFlight = true;
    try {
      setState(() => _isSaving = true);
      if (value) {
        // Device capability: biometrics OR the device PIN/pattern fallback.
        final canAuth = await BiometricService.canAuthenticate();
        if (!canAuth) {
          if (!mounted) return; // idle-logout can tear the screen down mid-prompt
          setState(() => _isSaving = false);
          _showInfo(
            'Biometrics Not Available',
            'This device does not support biometric or device-credential unlock.',
          );
          return;
        }
        final enrolled = await BiometricService.isEnrolled();
        if (!enrolled && !await BiometricService.isDeviceSupported()) {
          if (!mounted) return;
          setState(() => _isSaving = false);
          _showInfo(
            'Biometrics Not Set Up',
            'Please set up fingerprint, face recognition, or a screen lock in your device settings first.',
          );
          return;
        }
        // enableBiometricsWithResult runs the local_auth prompt (with the
        // device-credential fallback) and enrolls the device on the backend,
        // storing the returned biometric_token in secure storage.
        final result = await ref.read(authProvider.notifier).enableBiometricsWithResult();
        if (!result.success) {
          if (!mounted) return;
          setState(() => _isSaving = false);
          _showError(result.error ?? 'Failed to enable biometric login');
          return;
        }
        if (!mounted) return;
        setState(() => _biometricsEnabled = true);
        AppToast.show('Biometric unlock enabled', type: AppToastType.success);
      } else {
        // disableBiometrics revokes the enrollment on the backend (DELETE
        // /auth/biometric/enroll) and wipes the locally stored token.
        await ref.read(authProvider.notifier).disableBiometrics();
        if (!mounted) return;
        setState(() => _biometricsEnabled = false);
        AppToast.show('Biometric login disabled');
      }
      await _checkBiometricAvailability();
      if (mounted) setState(() => _isSaving = false);
    } finally {
      _authInFlight = false;
    }
  }

  // ---------------------------------------------------------------------
  // Sign-in & Security (Google SSO / password management)
  // ---------------------------------------------------------------------

  Future<void> _loadSignInSecurity({bool forceRefresh = false}) async {
    if (!mounted) return;
    setState(() => _isSecurityLoading = true);
    try {
      final me = await ref
          .read(authProvider.notifier)
          .getMe(forceRefresh: forceRefresh);
      if (!mounted) return;
      final notifier = ref.read(authProvider.notifier);
      final dynamic provider = me?['authProvider'];
      final dynamic hasPassword = me?['hasPassword'];
      setState(() {
        _authProvider = provider is String && provider.isNotEmpty
            ? provider
            : notifier.authProvider;
        _hasPassword =
            hasPassword is bool ? hasPassword : notifier.hasPassword;
        _isSecurityLoading = false;
      });
    } catch (e) {
      debugPrint('Failed to load sign-in security info: $e');
      if (mounted) setState(() => _isSecurityLoading = false);
    }
  }

  Future<void> _showCreatePasswordDialog() async {
    final newPasswordController = TextEditingController();
    final confirmPasswordController = TextEditingController();
    // Independent show/hide per field (settings parity with the web app).
    bool obscureNew = true;
    bool obscureConfirm = true;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('Create Password'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: newPasswordController,
                  obscureText: obscureNew,
                  // Live policy hint so the rules are known before submit.
                  onChanged: (_) => setDialogState(() {}),
                  decoration: InputDecoration(
                    labelText: 'New password',
                    hintText: 'Minimum 8 characters',
                    border: const OutlineInputBorder(),
                    suffixIcon: IconButton(
                      icon: Icon(obscureNew
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined),
                      onPressed: () =>
                          setDialogState(() => obscureNew = !obscureNew),
                    ),
                  ),
                ),
                PasswordPolicyChecklist(
                    password: newPasswordController.text),
                const SizedBox(height: 12),
                TextField(
                  controller: confirmPasswordController,
                  obscureText: obscureConfirm,
                  onSubmitted: (_) => Navigator.of(dialogContext).pop(true),
                  decoration: InputDecoration(
                    labelText: 'Confirm password',
                    border: const OutlineInputBorder(),
                    suffixIcon: IconButton(
                      icon: Icon(obscureConfirm
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined),
                      onPressed: () => setDialogState(
                          () => obscureConfirm = !obscureConfirm),
                    ),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Create'),
            ),
          ],
        ),
      ),
    );

    if (confirmed != true) return;
    final password = newPasswordController.text;
    final confirmPassword = confirmPasswordController.text;
    newPasswordController.dispose();
    confirmPasswordController.dispose();

    // Full backend policy mirrored client-side (length + letter/digit +
    // denylist) with the exact backend error sentences.
    final policyError = validatePasswordPolicy(password);
    if (policyError != null) {
      AppToast.show(policyError, type: AppToastType.error);
      return;
    }
    if (password != confirmPassword) {
      AppToast.show('Passwords do not match', type: AppToastType.error);
      return;
    }

    await _submitPassword(() => ref.read(authProvider.notifier).setPassword(password),
        successMessage: 'Password created. You can now also sign in with your email.');
  }

  Future<void> _showChangePasswordDialog() async {
    final currentPasswordController = TextEditingController();
    final newPasswordController = TextEditingController();
    final confirmPasswordController = TextEditingController();
    // Independent show/hide per field (settings parity with the web app).
    bool obscureCurrent = true;
    bool obscureNew = true;
    bool obscureConfirm = true;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('Change Password'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: currentPasswordController,
                  obscureText: obscureCurrent,
                  decoration: InputDecoration(
                    labelText: 'Current password',
                    border: const OutlineInputBorder(),
                    suffixIcon: IconButton(
                      icon: Icon(obscureCurrent
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined),
                      onPressed: () => setDialogState(
                          () => obscureCurrent = !obscureCurrent),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: newPasswordController,
                  obscureText: obscureNew,
                  // Live policy hint so the rules are known before submit.
                  onChanged: (_) => setDialogState(() {}),
                  decoration: InputDecoration(
                    labelText: 'New password',
                    hintText: 'Minimum 8 characters',
                    border: const OutlineInputBorder(),
                    suffixIcon: IconButton(
                      icon: Icon(obscureNew
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined),
                      onPressed: () =>
                          setDialogState(() => obscureNew = !obscureNew),
                    ),
                  ),
                ),
                PasswordPolicyChecklist(
                    password: newPasswordController.text),
                const SizedBox(height: 12),
                TextField(
                  controller: confirmPasswordController,
                  obscureText: obscureConfirm,
                  onSubmitted: (_) => Navigator.of(dialogContext).pop(true),
                  decoration: InputDecoration(
                    labelText: 'Confirm new password',
                    border: const OutlineInputBorder(),
                    suffixIcon: IconButton(
                      icon: Icon(obscureConfirm
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined),
                      onPressed: () => setDialogState(
                          () => obscureConfirm = !obscureConfirm),
                    ),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Change'),
            ),
          ],
        ),
      ),
    );

    if (confirmed != true) return;
    final currentPassword = currentPasswordController.text;
    final password = newPasswordController.text;
    final confirmPassword = confirmPasswordController.text;
    currentPasswordController.dispose();
    newPasswordController.dispose();
    confirmPasswordController.dispose();

    if (currentPassword.isEmpty) {
      AppToast.show('Please enter your current password',
          type: AppToastType.error);
      return;
    }
    // Full backend policy mirrored client-side (length + letter/digit +
    // denylist) with the exact backend error sentences.
    final policyError = validatePasswordPolicy(password);
    if (policyError != null) {
      AppToast.show(policyError, type: AppToastType.error);
      return;
    }
    if (password != confirmPassword) {
      AppToast.show('Passwords do not match', type: AppToastType.error);
      return;
    }

    await _submitPassword(
        () => ref
            .read(authProvider.notifier)
            .changePassword(currentPassword, password),
        successMessage: 'Password updated successfully');
  }

  Future<void> _submitPassword(Future<void> Function() action,
      {required String successMessage}) async {
    if (!mounted) return;
    setState(() => _isPasswordBusy = true);
    try {
      await action();
      AppToast.show(successMessage, type: AppToastType.success);
      await _loadSignInSecurity(forceRefresh: true);
    } catch (e) {
      AppToast.show(_friendlyError(e), type: AppToastType.error);
      // PASSWORD_ALREADY_SET / NO_PASSWORD_SET → refresh so the correct
      // tile (create vs change) is shown.
      await _loadSignInSecurity(forceRefresh: true);
    } finally {
      if (mounted) setState(() => _isPasswordBusy = false);
    }
  }

  String _friendlyError(Object e) {
    final message = e.toString();
    if (message.startsWith('Exception: ')) {
      return message.substring('Exception: '.length);
    }
    return message;
  }

  Widget _signInSecurityCard() {
    final colors = AppTheme.colors;
    // 'local+google' (and any linked-provider variant) must be treated as a
    // Google-capable account, not only the exact 'google' value.
    final isGoogle = (_authProvider ?? '').toLowerCase().contains('google');
    final badgeLabel = isGoogle ? 'Google account' : 'Email & password';
    final badgeColor = isGoogle ? AppColors.primary : AppColors.success;
    final badgeBg = isGoogle ? AppColors.primaryBg : AppColors.successBg;
    final hasPassword = _hasPassword;

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 24),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border.all(color: colors.border),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Sign-in & Security',
                  style: TextStyle(
                    color: colors.text,
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: badgeBg,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      isGoogle
                          ? Icons.account_circle_outlined
                          : Icons.lock_outline,
                      size: 14,
                      color: badgeColor,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      badgeLabel,
                      style: TextStyle(
                        color: badgeColor,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (_isSecurityLoading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: Row(
                children: [
                  SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  SizedBox(width: 12),
                  Text('Loading sign-in info...'),
                ],
              ),
            )
          else if (hasPassword != true)
            // null (unknown) and false both fall into "Create password": if a
            // password actually exists, the backend answers with the
            // PASSWORD_ALREADY_SET code and the app surfaces it — the user is
            // never left without a password action.
            _securityTile(
              icon: Icons.password_outlined,
              title: 'Create password',
              subtitle:
                  'Add a password so you can also sign in with your email',
              onTap: _isPasswordBusy ? null : _showCreatePasswordDialog,
            )
          else
            _securityTile(
              icon: Icons.lock_outline,
              title: 'Change password',
              subtitle: 'Update your account password',
              onTap: _isPasswordBusy ? null : _showChangePasswordDialog,
            ),
        ],
      ),
    );
  }

  Widget _securityTile({
    required IconData icon,
    required String title,
    required String subtitle,
    VoidCallback? onTap,
  }) {
    final colors = AppTheme.colors;
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: colors.background,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: colors.primaryBg,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Icon(icon, color: colors.primary, size: 20),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        color: colors.text,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: TextStyle(
                        color: colors.textSecondary,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(Icons.chevron_right, color: colors.textSecondary, size: 20),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _handleLogout() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Logout'),
        content: const Text('Are you sure you want to logout?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: TextButton.styleFrom(foregroundColor: AppColors.error),
            child: const Text('Logout'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await ref.read(authProvider.notifier).logout();
      if (mounted) context.go('/login');
    }
  }

  String get _kycTier {
    final status = _kycStatus;
    if (status == null) return 'Tier 0';
    if (status.isTier3Verified) return 'Tier 3';
    if (status.isTier2Verified) return 'Tier 2';
    if (status.isTier1Verified) return 'Tier 1';
    return 'Tier 0';
  }

  String get _kycUpgradeLabel {
    switch (_kycTier) {
      case 'Tier 0':
        return 'Upgrade to Tier 1 (Verify BVN/NIN)';
      case 'Tier 1':
        return 'Upgrade to Tier 2 (Verify both)';
      case 'Tier 2':
        return 'Upgrade to Tier 3 (Business KYC)';
      default:
        return 'Fully Verified';
    }
  }

  String _titleCase(String value) {
    if (value.isEmpty) return value;
    return value[0].toUpperCase() + value.substring(1);
  }

  void _showError(Object error) {
    AppToast.show(ApiService.extractErrorMessage(error), type: AppToastType.error);
  }

  /// Opens the official Metricorex support/contact page in an in-app
  /// web view (Help Center + Contact Support both land on
  /// https://metricorex.com/contact).
  void _openSupportWebView(String title) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const InAppWebViewScreen(
          title: 'Help & Support',
          url: 'https://metricorex.com/contact',
        ),
      ),
    );
  }

  /// ACCOUNT DELETION (Apple Guideline 5.1.1(v) / Google Play policy):
  /// opens the official deletion page — https://metricorex.com/delete-account —
  /// inside the app (web view on mobile; a new tab on Flutter web, where
  /// webview_flutter has no implementation). The page emails a confirmation
  /// link so the request is owner-verified before anything is erased.
  void _openDeleteAccount() {
    const url = 'https://metricorex.com/delete-account';
    if (kIsWeb) {
      launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
      return;
    }
    // Embed mode strips the marketing site Header/Footer so the flow reads
    // like a native Settings screen (same ?embed=1 the web Settings iframes).
    const embedUrl = 'https://metricorex.com/delete-account?embed=1';
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const InAppWebViewScreen(
          title: 'Delete Account',
          url: embedUrl,
        ),
      ),
    );
  }

  void _showInfo(String title, String message) {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppTheme.colors;
    final themeState = ref.watch(themeProvider);
    final isDarkMode = themeState.mode == ThemeMode.dark;

    if (_isLoading) {
      return Scaffold(
        backgroundColor: colors.background,
        body: const SafeArea(
          child: Center(child: CircularProgressIndicator(color: AppColors.primary)),
        ),
      );
    }

    return Scaffold(
      backgroundColor: colors.background,
      body: SafeArea(
        child: Column(
          children: [
            Container(
              color: colors.surface,
              padding: const EdgeInsets.all(24),
              child: Row(
                children: [
                  IconButton(
                    icon: Icon(Icons.arrow_back, color: colors.text),
                    onPressed: () => context.pop(),
                  ),
                  Expanded(
                    child: Text(
                      widget.title,
                      style: TextStyle(
                        color: colors.text,
                        fontSize: 24,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  const SizedBox(width: 40),
                ],
              ),
            ),
            Expanded(
              child: RefreshIndicator(
                onRefresh: _fetchData,
                child: ListView(
                  padding: const EdgeInsets.only(bottom: 24),
                  children: [
                    _profileSection(),
                    _sectionTitle('Sign-in & Security'),
                    _signInSecurityCard(),
                    _sectionTitle('Verification & KYC'),
                    _kycCard(),
                    // BUSINESS IDENTITY — owner only. Invited members and
                    // invited admins never see (or edit) business profile
                    // rows; their contact details live in their OWN profile.
                    if (_isBusinessAdmin) ...[
                      _sectionTitle('Business'),
                      _settingItem(
                        icon: Icons.business_outlined,
                        title: 'Business Profile',
                        subtitle: _settings?.industry,
                        onTap: _showEditProfileModal,
                      ),
                    ],
                    _settingItem(
                      icon: Icons.mail_outline,
                      title: 'Update Email',
                      // The OWNER edits the BUSINESS email; invited members
                      // edit their OWN (personal) contact details instead —
                      // the backend enforces the same split (owner-only for
                      // /settings/update-contact).
                      subtitle: _isBusinessAdmin
                          ? (_settings?.email ?? '')
                          : (ref.watch(userProfileProvider).email.isNotEmpty
                              ? ref.watch(userProfileProvider).email
                              : 'Your personal email address'),
                      onTap: () => _isBusinessAdmin
                          ? _showContactModal('email')
                          : _showPersonalProfileModal(),
                    ),
                    _settingItem(
                      icon: Icons.call_outlined,
                      title: 'Update Phone',
                      subtitle: _isBusinessAdmin
                          ? (_settings?.phoneNumber ?? '')
                          : (ref.watch(userProfileProvider).phoneNumber?.isNotEmpty ?? false
                              ? ref.watch(userProfileProvider).phoneNumber
                              : 'Your personal phone number'),
                      onTap: () => _isBusinessAdmin
                          ? _showContactModal('phone')
                          : _showPersonalProfileModal(),
                    ),
                    _settingItem(
                      icon: Icons.verified_user_outlined,
                      title: 'KYC Status',
                      subtitle: _titleCase(_kycStatus?.business.status ?? 'none'),
                      onTap: _kycTier == 'Tier 3'
                          ? null
                          : () => context.go(_kycTier == 'Tier 2' ? '/main/business-kyc' : '/kyc-prompt'),
                    ),
                    _settingItem(
                      icon: Icons.card_giftcard_rounded,
                      title: 'Refer & Earn',
                      subtitle: 'Your referral code, earnings and history',
                      onTap: () => context.push('/main/referrals'),
                    ),
                    _sectionTitle('Transaction Security'),
                    _otpToggleCard(),
                    _pinManagementCard(),
                    _otpPreferenceCard(),
                    _sectionTitle('Subscription'),
                    _settingItem(
                      icon: Icons.credit_card_outlined,
                      title: _subscription?.planName ?? 'Free Plan',
                      subtitle: _subscription?.subscriptionStatus == 'active' ? 'Active' : 'Inactive',
                      onTap: () => context.go('/main/subscription'),
                    ),
                    _sectionTitle('Appearance'),
                    _settingItem(
                      icon: isDarkMode ? Icons.dark_mode_outlined : Icons.light_mode_outlined,
                      title: 'Dark Mode',
                      subtitle: 'Currently ${isDarkMode ? 'enabled' : 'disabled'}',
                      trailing: themeState.isLoading
                          ? const SizedBox(
                              width: 24,
                              height: 24,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Switch(
                              value: isDarkMode,
                              onChanged: (value) {
                                ref
                                    .read(themeProvider.notifier)
                                    .toggleTheme(value ? ThemeMode.dark : ThemeMode.light);
                              },
                            ),
                    ),
                    _settingItem(
                      icon: Icons.public_outlined,
                      title: 'Timezone',
                      subtitle: _currentTimezoneLabel,
                      trailing: _isSavingTimezone
                          ? const SizedBox(
                              width: 24,
                              height: 24,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Icon(
                              Icons.keyboard_arrow_down,
                              color: AppTheme.colors.textSecondary,
                            ),
                      onTap: _isSavingTimezone ? null : _showTimezonePicker,
                    ),
                    _settingItem(
                      icon: Icons.schedule_outlined,
                      title: 'Time Format',
                      subtitle: AppTimezone.instance.is24h ? '24-hour clock' : '12-hour clock (AM/PM)',
                      trailing: _isSavingTimeFormat
                          ? const SizedBox(
                              width: 24,
                              height: 24,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : SegmentedButton<bool>(
                              segments: const [
                                ButtonSegment(value: true, label: Text('24h')),
                                ButtonSegment(value: false, label: Text('12h')),
                              ],
                              selected: {AppTimezone.instance.is24h},
                              showSelectedIcon: false,
                              style: const ButtonStyle(
                                visualDensity: VisualDensity.compact,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              onSelectionChanged: (selection) {
                                final want24 = selection.first;
                                if (want24 != AppTimezone.instance.is24h) {
                                  _handleTimeFormatChanged(want24);
                                }
                              },
                            ),
                    ),
                    _sectionTitle('Security'),
                    _settingItem(
                      icon: Icons.fingerprint,
                      title: 'Biometric Login',
                      subtitle: _biometricsEnabled
                          ? 'Enabled'
                          : (!_hasBiometricHardware && !_deviceCredentialSupported
                              ? 'Not available on this device'
                              : (_biometricsAvailable
                                  ? 'Disabled'
                                  : 'Use biometrics or device PIN')),
                      trailing: Switch(
                        value: _biometricsEnabled,
                        onChanged: (_isSaving ||
                                (!_biometricsAvailable &&
                                    !_deviceCredentialSupported &&
                                    !_biometricsEnabled))
                            ? null
                            : _handleBiometricToggle,
                      ),
                    ),
                    _settingItem(
                      icon: Icons.lock_outline,
                      title: 'Change Password',
                      onTap: () => context.push('/forgot-password'), // push so back works
                    ),
                    _sectionTitle('Support'),
                    _settingItem(
                      icon: Icons.support_agent_rounded,
                      title: 'MetricAi Support',
                      subtitle:
                          'Chat with our support team — replies land right here',
                      onTap: () => context.push('/main/metric-ai?support=1'),
                    ),
                    _settingItem(
                      icon: Icons.tour_outlined,
                      title: 'Take the App Tour',
                      subtitle: 'Replay the guided walkthrough of key features',
                      onTap: () => showAppTour(context),
                    ),
                    _settingItem(
                      icon: Icons.help_outline,
                      title: 'Help Center',
                      subtitle: 'Guides and answers on metricorex.com',
                      onTap: () => _openSupportWebView('Help Center'),
                    ),
                    _settingItem(
                      icon: Icons.chat_bubble_outline,
                      title: 'Contact Support',
                      subtitle: 'Reach the team via metricorex.com/contact',
                      onTap: () => _openSupportWebView('Contact Support'),
                    ),
                    _settingItem(
                      icon: Icons.system_update_outlined,
                      title: 'Check for Updates',
                      subtitle: _appVersionLabel ??
                          'See if a newer version of MetriCorex is available',
                      onTap: () => AppUpdateService.instance.checkManually(),
                    ),
                    _settingItem(
                      icon: Icons.delete_outline,
                      title: 'Delete Account',
                      subtitle:
                          'Request account deletion — we email you a confirmation link',
                      onTap: _openDeleteAccount,
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(24, 16, 24, 0),
                      child: OutlinedButton.icon(
                        onPressed: _handleLogout,
                        style: OutlinedButton.styleFrom(
                          foregroundColor: AppColors.error,
                          side: const BorderSide(color: AppColors.error),
                          padding: const EdgeInsets.symmetric(vertical: 16),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                        icon: const Icon(Icons.logout_outlined),
                        label: const Text('Logout'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _profileSection() {
    final colors = AppTheme.colors;
    final profile = ref.watch(userProfileProvider);
    // IDENTITY SEPARATION: the profile header shows ONLY the signed-in user's
    // own identity. NEVER fall back to the business name/email here — invited
    // members must not see the company's contact details on their profile.
    // (Business identity lives in the Business Profile row for the owner.)
    final name = profile.name.isNotEmpty ? profile.name : 'My Profile';
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Row(
        children: [
          GestureDetector(
            onTap: _isUploadingAvatar ? null : _pickAndUploadAvatar,
            child: Stack(
              children: [
                AvatarWithInitials(
                  name: name,
                  imageUrl: profile.avatarUrl,
                  radius: 30,
                ),
                if (_isUploadingAvatar)
                  const Positioned.fill(
                    child: Center(
                      child: SizedBox(
                        width: 22,
                        height: 22,
                        child: CircularProgressIndicator(strokeWidth: 2.4, color: Colors.white),
                      ),
                    ),
                  ),
                Positioned(
                  right: -2,
                  bottom: -2,
                  child: Container(
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(
                      color: colors.primary,
                      shape: BoxShape.circle,
                      border: Border.all(color: colors.surface, width: 2),
                    ),
                    child: const Icon(
                      Icons.camera_alt_rounded,
                      size: 13,
                      color: Colors.white,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  name,
                  style: TextStyle(color: colors.text, fontSize: 18, fontWeight: FontWeight.w600),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 4),
                Text(
                  // OWN identity only — no business email fallback.
                  profile.email.isNotEmpty ? profile.email : '',
                  style: TextStyle(color: colors.textSecondary, fontSize: 14),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 2),
                Text(
                  'Tap the photo to change your profile picture',
                  style: TextStyle(color: colors.textSecondary, fontSize: 11),
                ),
              ],
            ),
          ),
          _roundIconButton(
            icon: Icons.edit,
            onTap: _showEditProfileModal,
          ),
        ],
      ),
    );
  }

  /// Pick an image from the gallery/camera and upload it as the user's
  /// profile picture (POST /settings/profile/avatar). Updates the shared
  /// user_profileProvider so chat/dashboard reflect the new picture.
  Future<void> _pickAndUploadAvatar() async {
    try {
      final picker = ImagePicker();
      final picked = await showModalBottomSheet<ImageSource>(
        context: context,
        builder: (sheetContext) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 8),
              ListTile(
                leading: const Icon(Icons.photo_library_outlined),
                title: const Text('Choose from gallery'),
                onTap: () => Navigator.of(sheetContext).pop(ImageSource.gallery),
              ),
              ListTile(
                leading: const Icon(Icons.photo_camera_outlined),
                title: const Text('Take a photo'),
                onTap: () => Navigator.of(sheetContext).pop(ImageSource.camera),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      );
      if (picked == null || !mounted) return;

      final pickedFile = await picker.pickImage(
        source: picked,
        maxWidth: 1024,
        maxHeight: 1024,
        imageQuality: 85,
      );
      // The camera/gallery can stay open for 30s+ — idle logout or a
      // session-expiry redirect may dispose this screen meanwhile.
      if (pickedFile == null || !mounted) return;

      setState(() => _isUploadingAvatar = true);
      final url = await ApiService().uploadProfileAvatar(File(pickedFile.path));
      if (url != null && url.isNotEmpty) {
        ref.read(userProfileProvider.notifier).setAvatar(url);
        if (mounted) {
          AppToast.show('Profile picture updated', type: AppToastType.success);
        }
      } else {
        if (mounted) {
          AppToast.show('Could not upload picture. Try again.', type: AppToastType.error);
        }
      }
    } catch (e) {
      debugPrint('Avatar upload failed: $e');
      if (mounted) {
        AppToast.show(ApiService.extractErrorMessage(e), type: AppToastType.error);
      }
    } finally {
      if (mounted) setState(() => _isUploadingAvatar = false);
    }
  }

  Widget _kycCard() {
    final colors = AppTheme.colors;
    final fullyVerified =
        _kycStatus?.user.bvnStatus == 'verified' && _kycStatus?.user.ninStatus == 'verified';

    return Container(
      margin: const EdgeInsets.fromLTRB(24, 8, 24, 20),
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Column(
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: colors.primary,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Text(
                  _kycTier,
                  style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold),
                ),
              ),
              const SizedBox(width: 12),
              Text(
                fullyVerified ? 'Fully Verified' : 'Verification Pending',
                style: TextStyle(color: colors.text, fontSize: 16, fontWeight: FontWeight.w600),
              ),
            ],
          ),
          const SizedBox(height: 20),
          _kycRow('BVN Status', _kycStatus?.user.bvnStatus ?? 'none'),
          const SizedBox(height: 12),
          _kycRow('NIN Status', _kycStatus?.user.ninStatus ?? 'none'),
          const SizedBox(height: 12),
          _kycRow('Business KYC', _kycStatus?.business.status ?? 'none'),
          if (_kycTier != 'Tier 3') ...[
            const SizedBox(height: 24),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: () => context.go(_kycTier == 'Tier 2' ? '/main/business-kyc' : '/kyc-prompt'),
                icon: const Icon(Icons.arrow_forward, size: 18),
                label: Text(_kycUpgradeLabel),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _kycRow(String label, String status) {
    final colors = AppTheme.colors;
    final verified = status == 'verified';
    final statusColor = verified ? AppColors.success : AppColors.warning;
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(label, style: TextStyle(color: colors.textSecondary, fontSize: 14)),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: statusColor.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(
            _titleCase(status),
            style: TextStyle(color: statusColor, fontSize: 12, fontWeight: FontWeight.w600),
          ),
        ),
      ],
    );
  }

  Widget _sectionTitle(String title) {
    final colors = AppTheme.colors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 18, 24, 8),
      child: Text(
        title,
        style: TextStyle(color: colors.text, fontSize: 18, fontWeight: FontWeight.w600),
      ),
    );
  }

  Widget _settingItem({
    required IconData icon,
    required String title,
    String? subtitle,
    VoidCallback? onTap,
    Widget? trailing,
  }) {
    final colors = AppTheme.colors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: colors.surface,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: colors.primaryBg,
                  borderRadius: BorderRadius.circular(22),
                ),
                child: Icon(icon, color: colors.primary, size: 22),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(color: colors.text, fontSize: 16, fontWeight: FontWeight.w500),
                    ),
                    if (subtitle != null && subtitle.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        subtitle,
                        style: TextStyle(color: colors.textSecondary, fontSize: 14),
                      ),
                    ],
                  ],
                ),
              ),
              trailing ??
                  (onTap == null
                      ? const SizedBox.shrink()
                      : Icon(Icons.chevron_right, color: colors.textSecondary)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _otpPreferenceCard() {
    final colors = AppTheme.colors;
    return Container(
      margin: const EdgeInsets.fromLTRB(24, 0, 24, 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Receive Transaction OTP via:',
            style: TextStyle(color: colors.textSecondary, fontSize: 14),
          ),
          const SizedBox(height: 12),
          Row(
            children: ['email', 'sms', 'whatsapp', 'both'].map((pref) {
              final selected = _otpPreference == pref;
              return Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => _handleUpdateOtpPreference(pref),
                    child: Container(
                      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
                      decoration: BoxDecoration(
                        color: selected ? colors.primary.withValues(alpha: 0.08) : colors.background,
                        border: Border.all(color: selected ? colors.primary : colors.border),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        pref.toUpperCase(),
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: selected ? colors.primary : colors.textSecondary,
                          fontSize: 10,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ),
                ),
              );
            }).toList(),
          ),
        ],
      ),
    );
  }

  Widget _otpToggleCard() {
    final colors = AppTheme.colors;
    return Container(
      margin: const EdgeInsets.fromLTRB(24, 0, 24, 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Require OTP for Transfers',
                style: TextStyle(color: colors.text, fontSize: 16, fontWeight: FontWeight.w500),
              ),
              const SizedBox(height: 4),
              Text(
                'Add an extra layer of security for transfers',
                style: TextStyle(color: colors.textSecondary, fontSize: 14),
              ),
            ],
          ),
          Switch(
            value: _otpEnabled,
            onChanged: _isSaving ? null : _handleToggleOtp,
            activeThumbColor: colors.primary,
          ),
        ],
      ),
    );
  }

  Widget _pinManagementCard() {
    final colors = AppTheme.colors;
    return Container(
      margin: const EdgeInsets.fromLTRB(24, 0, 24, 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Transaction PIN',
            style: TextStyle(color: colors.text, fontSize: 16, fontWeight: FontWeight.w500),
          ),
          const SizedBox(height: 4),
          Text(
            _pinCreated ? 'PIN is set. Required for all transfers.' : 'Create a PIN for extra transfer security.',
            style: TextStyle(color: colors.textSecondary, fontSize: 14),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              onPressed: _isSaving
                  ? null
                  : () {
                      if (_pinCreated) {
                        _showPinUpdateModal();
                      } else {
                        _showPinCreateModal();
                      }
                    },
              child: Text(_pinCreated ? 'Update PIN' : 'Create PIN'),
            ),
          ),
        ],
      ),
    );
  }

  void _showPinCreateModal() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => _modalShell(
        title: 'Create Transaction PIN',
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _fieldLabel('Enter 4-digit PIN'),
            PinInputBoxes(controller: _pinController),
            const SizedBox(height: 24),
            ElevatedButton(
              onPressed: _isSaving ? null : _handleCreatePin,
              child: _isSaving
                  ? const SizedBox(
                      height: 20,
                      width: 20,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                    )
                  : const Text('Create PIN'),
            ),
          ],
        ),
      ),
    );
  }

  void _showPinUpdateModal() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => _modalShell(
        title: 'Update Transaction PIN',
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ElevatedButton(
              onPressed: _isSaving ? null : _handleSendPinUpdateOtp,
              child: const Text('Send OTP'),
            ),
            const SizedBox(height: 16),
            _fieldLabel('Enter 6-digit OTP'),
            TextField(
              controller: _otpController,
              decoration: const InputDecoration(hintText: 'OTP'),
              keyboardType: TextInputType.number,
              maxLength: 6,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 24),
            ),
            const SizedBox(height: 16),
            _fieldLabel('Enter new 4-digit PIN'),
            PinInputBoxes(controller: _newPinController),
            const SizedBox(height: 24),
            ElevatedButton(
              onPressed: _isSaving ? null : _handleUpdatePin,
              child: _isSaving
                  ? const SizedBox(
                      height: 20,
                      width: 20,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                    )
                  : const Text('Update PIN'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _roundIconButton({required IconData icon, required VoidCallback onTap}) {
    final colors = AppTheme.colors;
    return InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: onTap,
      child: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: colors.primaryBg,
          shape: BoxShape.circle,
        ),
        child: Icon(icon, color: colors.primary, size: 20),
      ),
    );
  }

  /// Only the business OWNER (the admin who registered the account —
  /// businesses.owner_id) may edit the BUSINESS profile. The registrant's
  /// role string is 'admin', the SAME role invited admins get, so the
  /// role string alone cannot be trusted: the server-computed
  /// profile.isOwner flag (adopted from GET /settings → profile) is the
  /// authoritative signal, with a role=='owner' fallback for older backends.
  bool get _isBusinessAdmin {
    final profile = ref.read(userProfileProvider);
    if (profile.isOwner) return true;
    final role = (profile.role ?? '').toLowerCase();
    return role == 'owner';
  }

  void _showEditProfileModal() {
    // Business-profile editing is for business admins ONLY. Invited members
    // get their PERSONAL profile editor (name + phone; email is read-only).
    if (!_isBusinessAdmin) {
      _showPersonalProfileModal();
      return;
    }
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => StatefulBuilder(
        builder: (context, setModalState) => _modalShell(
          title: 'Edit Profile',
          // Scrollable so Industry is always reachable on small screens / with
          // the keyboard up (the fixed Column used to push it off-screen,
          // which read as "the industry section never loads").
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _fieldLabel('Business Name'),
                TextField(
                  controller: _nameController,
                  decoration: const InputDecoration(hintText: 'Business Name'),
                ),
                const SizedBox(height: 16),
                _fieldLabel('Industry'),
                InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: () => _showIndustryPicker(onSelected: () => setModalState(() {})),
                  child: InputDecorator(
                    decoration: const InputDecoration(),
                    child: Text(
                      _editIndustry.isEmpty ? 'Select Industry' : _editIndustry,
                      style: TextStyle(
                        color: _editIndustry.isEmpty
                            ? AppTheme.colors.textSecondary
                            : AppTheme.colors.text,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 24),
                ElevatedButton(
                  onPressed: _isSaving ? null : _handleUpdateProfile,
                  child: _isSaving
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                        )
                      : const Text('Save Changes'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _showContactModal(String type) {
    _contactType = type;
    _contactController.text = type == 'email' ? (_settings?.email ?? '') : (_settings?.phoneNumber ?? '');
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => _modalShell(
        title: 'Update ${type == 'email' ? 'Email' : 'Phone'}',
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _fieldLabel('New ${type == 'email' ? 'Email Address' : 'Phone Number'}'),
            TextField(
              controller: _contactController,
              decoration: InputDecoration(hintText: type == 'email' ? 'Email Address' : 'Phone Number'),
              keyboardType: type == 'email' ? TextInputType.emailAddress : TextInputType.phone,
              textCapitalization: TextCapitalization.none,
            ),
            const SizedBox(height: 24),
            ElevatedButton(
              onPressed: _isSaving ? null : _handleRequestContactUpdate,
              child: const Text('Send OTP'),
            ),
          ],
        ),
      ),
    );
  }

  void _showOtpModal() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => _modalShell(
        title: 'Verify OTP',
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Enter the 6-digit code sent to your new $_contactType',
              style: TextStyle(color: AppTheme.colors.textSecondary, fontSize: 14),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _otpController,
              decoration: const InputDecoration(hintText: 'Enter OTP'),
              keyboardType: TextInputType.number,
              maxLength: 6,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 24),
            ),
            const SizedBox(height: 16),
            ElevatedButton(
              onPressed: _isSaving ? null : _handleVerifyContactUpdate,
              child: const Text('Verify & Update'),
            ),
          ],
        ),
      ),
    );
  }

  void _showIndustryPicker({VoidCallback? onSelected}) {
    _industrySearchController.clear();
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) {
        var query = '';
        return StatefulBuilder(
          builder: (context, setModalState) {
            final filtered = _businessIndustries
                .where((industry) => industry.toLowerCase().contains(query.toLowerCase()))
                .toList();
            return _modalShell(
              title: 'Select Industry',
              heightFactor: 0.8,
              child: Column(
                children: [
                  TextField(
                    controller: _industrySearchController,
                    decoration: const InputDecoration(
                      hintText: 'Search industries...',
                      prefixIcon: Icon(Icons.search),
                    ),
                    onChanged: (value) => setModalState(() => query = value),
                  ),
                  const SizedBox(height: 16),
                  Expanded(
                    child: ListView.separated(
                      itemCount: filtered.length,
                      separatorBuilder: (context, index) => const SizedBox(height: 8),
                      itemBuilder: (context, index) {
                        final industry = filtered[index];
                        return InkWell(
                          borderRadius: BorderRadius.circular(12),
                          onTap: () {
                            setState(() => _editIndustry = industry);
                            onSelected?.call();
                            Navigator.of(context).pop();
                          },
                          child: Container(
                            padding: const EdgeInsets.all(16),
                            decoration: BoxDecoration(
                              color: AppTheme.colors.background,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Text(
                              industry,
                              style: TextStyle(color: AppTheme.colors.text, fontSize: 16),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Widget _modalShell({
    required String title,
    required Widget child,
    double? heightFactor,
  }) {
    final colors = AppTheme.colors;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    final content = Container(
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Column(
        mainAxisSize: heightFactor == null ? MainAxisSize.min : MainAxisSize.max,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                title,
                style: TextStyle(color: colors.text, fontSize: 20, fontWeight: FontWeight.bold),
              ),
              IconButton(
                icon: Icon(Icons.close, color: colors.text),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
          const SizedBox(height: 16),
          child,
        ],
      ),
    );

    return Padding(
      padding: EdgeInsets.fromLTRB(24, 24, 24, bottomInset + 24),
      child: heightFactor == null
          ? content
          : FractionallySizedBox(heightFactor: heightFactor, child: content),
    );
  }

  Widget _fieldLabel(String label) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(
        label,
        style: TextStyle(
          color: AppTheme.colors.text,
          fontSize: 14,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}

/// Searchable bottom-sheet picker for the business timezone.
///
/// Lists the shared IANA timezone catalogue ([timezoneData]) with the current
/// selection pre-checked; picking one switches the app instantly via
/// [AppTimezone] and persists to the business record.
class _TimezonePickerSheet extends StatefulWidget {
  final String selected;
  final bool saving;
  final ValueChanged<String> onSelected;

  const _TimezonePickerSheet({
    required this.selected,
    required this.saving,
    required this.onSelected,
  });

  @override
  State<_TimezonePickerSheet> createState() => _TimezonePickerSheetState();
}

class _TimezonePickerSheetState extends State<_TimezonePickerSheet> {
  final _searchController = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppTheme.colors;
    final query = _query.trim().toLowerCase();
    final filtered = query.isEmpty
        ? timezoneData
        : timezoneData.where((entry) {
            final name = (entry['name'] ?? '').toLowerCase();
            final label = (entry['label'] ?? '').toLowerCase();
            return name.contains(query) || label.contains(query);
          }).toList();

    return FractionallySizedBox(
      heightFactor: 0.78,
      child: Container(
        padding: EdgeInsets.fromLTRB(24, 16, 24, 24 + MediaQuery.of(context).viewInsets.bottom),
        decoration: BoxDecoration(
          color: colors.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        ),
        child: Column(
          children: [
            Container(
              width: 44,
              height: 4,
              decoration: BoxDecoration(
                color: colors.borderVariant,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: Text(
                    'Select Timezone',
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.bold,
                      color: colors.text,
                    ),
                  ),
                ),
                IconButton(
                  icon: Icon(Icons.close, color: colors.text),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
            Text(
              'Dates and times across the app will use this zone.',
              style: TextStyle(fontSize: 12.5, color: colors.textSecondary),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              decoration: BoxDecoration(
                color: colors.surfaceVariant,
                borderRadius: BorderRadius.circular(14),
              ),
              child: TextField(
                controller: _searchController,
                decoration: InputDecoration(
                  border: InputBorder.none,
                  hintText: 'Search timezone...',
                  prefixIcon: Icon(Icons.search, color: colors.textSecondary),
                ),
                onChanged: (value) => setState(() => _query = value),
              ),
            ),
            const SizedBox(height: 12),
            Expanded(
              child: filtered.isEmpty
                  ? Center(
                      child: Text(
                        'No timezones found',
                        style: TextStyle(color: colors.textSecondary),
                      ),
                    )
                  : ListView.separated(
                      itemCount: filtered.length,
                      separatorBuilder: (_, __) => Divider(color: colors.border, height: 1),
                      itemBuilder: (context, index) {
                        final entry = filtered[index];
                        final name = entry['name'] ?? '';
                        final label = entry['label'] ?? name;
                        final selected = name == widget.selected;
                        return ListTile(
                          contentPadding: EdgeInsets.zero,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                          title: Text(
                            name,
                            style: TextStyle(
                              color: selected ? colors.primary : colors.text,
                              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                            ),
                          ),
                          subtitle: name == label
                              ? null
                              : Text(
                                  label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: colors.textSecondary,
                                  ),
                                ),
                          trailing: selected
                              ? Icon(Icons.check_circle, color: colors.primary)
                              : null,
                          onTap: widget.saving ? null : () => widget.onSelected(name),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
