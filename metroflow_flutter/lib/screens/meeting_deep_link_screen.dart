import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../models/meeting.dart';
import '../providers/auth_provider.dart';
import '../services/api.dart';
import '../utils/logger.dart';
import '../theme/app_theme.dart';
import 'video_call_screen.dart';

/// Deep-link landing for `metricorex://meetings/<code>` (and future host
/// paths): validates the meeting code, shows what/when, and joins straight
/// into the call room — the in-app counterpart of the web meeting-link
/// interstitial.
///
/// Robustness rules (the production "Access token required" bug):
///  - COLD-START RACE: this screen can open before AuthNotifier.checkAuth()
///    finished restoring the stored session. The first lookup now WAITS for
///    auth to settle (isLoading == false) so the token is always attached.
///  - EXPIRED SESSION: a signed-in user whose server session was reaped gets
///    401/403 — we say so and offer sign-in instead of a bare error.
///  - GUESTS: users who are not signed in can still JOIN via the public
///    /meetings/guest endpoints (validate → name → join), the same flow the
///    web link page offers.
class MeetingDeepLinkScreen extends ConsumerStatefulWidget {
  final String meetingCode;
  const MeetingDeepLinkScreen({super.key, required this.meetingCode});

  static Future<void> open(BuildContext context, String code) {
    return Navigator.of(context, rootNavigator: true).push(
      MaterialPageRoute(builder: (_) => MeetingDeepLinkScreen(meetingCode: code)),
    );
  }

  @override
  ConsumerState<MeetingDeepLinkScreen> createState() => _MeetingDeepLinkScreenState();
}

class _MeetingDeepLinkScreenState extends ConsumerState<MeetingDeepLinkScreen> {
  final _api = ApiService();
  final _nameController = TextEditingController();
  final _passwordController = TextEditingController();
  bool _loading = true;
  bool _joining = false;
  String? _error;
  bool _authError = false;
  Meeting? _meeting;
  bool _hasPassword = false;

  @override
  void initState() {
    super.initState();
    _waitForAuthThenLoad();
  }

  @override
  void dispose() {
    _nameController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  /// A cold-start deep link can reach this screen BEFORE the auth provider
  /// restored the stored session — firing the lookup then either rode a dead
  /// token or looked unauthenticated. Wait (bounded ~6s) for isLoading=false.
  Future<void> _waitForAuthThenLoad() async {
    int tries = 0;
    while (ref.read(authProvider).isLoading && tries < 60) {
      await Future.delayed(const Duration(milliseconds: 100));
      tries++;
    }
    if (mounted) _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
      _authError = false;
    });
    final signedIn = (ref.read(authProvider).token ?? '').isNotEmpty;
    try {
      // Signed-in users use the business-scoped lookup; guests use the
      // public guest validate endpoint. Both reveal the meeting preview.
      final response = signedIn
          ? await _api.getMeetingByCode(widget.meetingCode)
          : await _api.guestValidateMeeting(widget.meetingCode);
      final data = response.data;
      final payload = data['success'] == true ? data['data'] : null;
      if (payload is Map) {
        final Map<String, dynamic> m = Map<String, dynamic>.from(payload);
        // getMeetingByCode returns the meeting directly; guest validate
        // wraps it in { meeting: {...}, accessState }.
        final Map<String, dynamic> meetingJson =
            m.containsKey('meeting') && m['meeting'] is Map
                ? Map<String, dynamic>.from(m['meeting'] as Map)
                : m;
        if (!mounted) return;
        setState(() {
          _meeting = Meeting.fromJson(meetingJson);
          // Only the explicit flag counts — getMeetingByCode returns the raw
          // meeting row whose password field is the (non-empty) HASH.
          _hasPassword = meetingJson['hasPassword'] == true;
          _loading = false;
        });
      } else {
        if (!mounted) return;
        setState(() {
          _error = 'Meeting not found. Ask the host to share the link again.';
          _loading = false;
        });
      }
    } catch (e) {
      Logger.error('Meeting deep link lookup failed: $e');
      if (!mounted) return;
      final msg = ApiService.extractErrorMessage(e);
      final status = _statusCode(e);
      setState(() {
        // 401/403 = dead or missing session — tell the user to sign in
        // again instead of a raw error (the old "Access token required"
        // screen). Guest lookups can't produce these.
        _authError = signedIn && (status == 401 || status == 403);
        _error = _authError ? 'Your session has expired — sign in again to join this meeting.' : msg;
        _loading = false;
      });
    }
  }

  int? _statusCode(Object e) {
    if (e is DioException) return e.response?.statusCode;
    return null;
  }

  Future<void> _join() async {
    final meeting = _meeting;
    if (meeting == null || _joining) return;
    setState(() => _joining = true);
    try {
      final signedIn = (ref.read(authProvider).token ?? '').isNotEmpty;
      final response = signedIn
          ? await _api.joinMeeting(meeting.id, password: _passwordController.text.trim())
          : await _api.guestJoinMeeting(
              widget.meetingCode,
              _nameController.text.trim(),
              password: _passwordController.text.trim(),
            );
      final data = response.data;
      if (data['success'] == true && mounted) {
        final userName = signedIn
            ? await StorageService().getUserName()
            : _nameController.text.trim();
        final joinData = data['data'];
        final callingRaw = joinData is Map ? joinData['calling'] : null;
        final roomId = joinData is Map && joinData['roomId'] != null
            ? joinData['roomId'].toString()
            : meeting.id;
        await VideoCallScreen.showModal(
          context: context,
          roomId: roomId,
          title: meeting.title,
          isMeeting: true,
          userName: userName,
          calling: callingRaw is Map ? Map<String, dynamic>.from(callingRaw) : null,
        );
        if (mounted) Navigator.of(context).pop();
      }
    } catch (e) {
      Logger.error('Error joining meeting from deep link: $e');
      if (mounted) {
        // Password-protected meeting without a password yet → reveal the
        // password field instead of just erroring.
        if (_statusCode(e) == 403) {
          setState(() => _hasPassword = true);
        }
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(ApiService.extractErrorMessage(e))),
        );
      }
    } finally {
      if (mounted) setState(() => _joining = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppTheme.colors;
    final authState = ref.watch(authProvider);
    final signedIn = (authState.token ?? '').isNotEmpty;
    // Guests see a name field before they can join (backend requires one).
    final canJoin = signedIn || _nameController.text.trim().isNotEmpty;

    return Scaffold(
      backgroundColor: colors.surface,
      appBar: AppBar(
        backgroundColor: colors.surface,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.close_rounded),
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: const Text('Meeting Link'),
      ),
      body: SafeArea(
        child: Center(
          child: _loading
              ? const CircularProgressIndicator()
              : _error != null
                  ? Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.link_off_rounded, size: 48, color: colors.textSecondary),
                          const SizedBox(height: 12),
                          Text(
                            _error!,
                            textAlign: TextAlign.center,
                            style: TextStyle(color: colors.textSecondary),
                          ),
                          const SizedBox(height: 16),
                          FilledButton.icon(
                            onPressed: () {
                              if (_authError) {
                                // Send them to sign-in; capture the router
                                // BEFORE pop (the page is not a router route,
                                // so go() alone would leave the modal up).
                                final router = GoRouter.of(context);
                                Navigator.of(context).pop();
                                router.go('/login');
                              } else if (signedIn) {
                                _load();
                              } else {
                                Navigator.of(context).pop();
                              }
                            },
                            icon: Icon(_authError ? Icons.login_rounded : Icons.refresh_rounded),
                            label: Text(_authError ? 'Sign in' : (signedIn ? 'Retry' : 'Go back')),
                          ),
                          if (!_authError && !signedIn) ...[
                            const SizedBox(height: 8),
                            Text(
                              'Sign in to the Metroflow app first, then tap the link again.',
                              style: TextStyle(fontSize: 12, color: colors.textSecondary),
                            ),
                          ],
                        ],
                      ),
                    )
                  : Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Container(
                            padding: const EdgeInsets.all(20),
                            decoration: BoxDecoration(
                              color: colors.primaryBg,
                              borderRadius: BorderRadius.circular(20),
                              border: Border.all(color: colors.border),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  _meeting?.title.isNotEmpty == true
                                      ? _meeting!.title
                                      : 'Metroflow Meeting',
                                  style: TextStyle(
                                    fontSize: 20,
                                    fontWeight: FontWeight.w800,
                                    color: colors.text,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  'Code: ${widget.meetingCode}',
                                  style: TextStyle(fontSize: 13, color: colors.textSecondary),
                                ),
                                if ((_meeting?.description ?? '').isNotEmpty) ...[
                                  const SizedBox(height: 8),
                                  Text(
                                    _meeting!.description,
                                    maxLines: 3,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 13, color: colors.textSecondary),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(height: 20),
                          if (!signedIn) ...[
                            Text(
                              'Joining as a guest — tell the room who you are:',
                              style: TextStyle(fontSize: 13, color: colors.textSecondary),
                            ),
                            const SizedBox(height: 8),
                            TextField(
                              controller: _nameController,
                              textCapitalization: TextCapitalization.words,
                              maxLength: 60,
                              decoration: InputDecoration(
                                hintText: 'Your name',
                                counterText: '',
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(14),
                                ),
                              ),
                              onChanged: (_) => setState(() {}),
                            ),
                            const SizedBox(height: 12),
                          ],
                          if (_hasPassword) ...[
                            TextField(
                              controller: _passwordController,
                              obscureText: true,
                              decoration: InputDecoration(
                                hintText: 'Meeting password',
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(14),
                                ),
                              ),
                            ),
                            const SizedBox(height: 12),
                          ],
                          FilledButton.icon(
                            onPressed: _joining || !canJoin ? null : _join,
                            style: FilledButton.styleFrom(
                              padding: const EdgeInsets.symmetric(vertical: 14),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(14),
                              ),
                            ),
                            icon: _joining
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                                  )
                                : Icon(signedIn ? Icons.videocam_rounded : Icons.person_rounded),
                            label: Text(
                              _joining
                                  ? 'Joining…'
                                  : signedIn
                                      ? 'Join meeting'
                                      : 'Join as guest',
                            ),
                          ),
                          if (!signedIn) ...[
                            const SizedBox(height: 8),
                            Text(
                              'Prefer your account? Sign in to the app and tap the link again.',
                              textAlign: TextAlign.center,
                              style: TextStyle(fontSize: 12, color: colors.textSecondary),
                            ),
                          ],
                        ],
                      ),
                    ),
        ),
      ),
    );
  }
}
