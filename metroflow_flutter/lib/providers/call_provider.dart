import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../services/callkit_service.dart';
import '../services/socket_service.dart';
import '../services/api.dart';
import '../models/call.dart';
import '../utils/app_feedback.dart';

class IncomingCallState {
  final Call? call;
  final String? fromUserName;
  final bool isRinging;

  IncomingCallState({
    this.call,
    this.fromUserName,
    this.isRinging = false,
  });

  IncomingCallState copyWith({
    Call? call,
    String? fromUserName,
    bool? isRinging,
  }) {
    return IncomingCallState(
      call: call ?? this.call,
      fromUserName: fromUserName ?? this.fromUserName,
      isRinging: isRinging ?? this.isRinging,
    );
  }
}

final callProvider = NotifierProvider<CallNotifier, IncomingCallState>(CallNotifier.new);

class CallNotifier extends Notifier<IncomingCallState> {
  final SocketService _socketService = SocketService();
  final ApiService _apiService = ApiService();
  Timer? _ringTimeout;

  /// The call WE are dialing out (ringback playing). Used to stop the
  /// ringback on call:accepted / call:rejected / call:ended without touching
  /// the incoming-ring state.
  String? _outboundCallId;
  Timer? _outboundRingTimeout;

  @override
  IncomingCallState build() {
    // Set up socket listeners — REDIAL FIX: registration is now idempotent and
    // re-asserted from startOutboundRing()/presentIncomingCall() too, because
    // other screens (calls_screen, video_call_screen) temporarily overwrite the
    // same SocketService callback slots and previously restored them to null —
    // which permanently killed the ring lifecycle for the rest of the app
    // session (build() runs ONCE per Notifier lifetime).
    _registerSocketHandlers();

    ref.onDispose(() {
      _ringTimeout?.cancel();
      _ringTimeout = null;
      _outboundRingTimeout?.cancel();
      _outboundRingTimeout = null;
      AppFeedback.stopRingtone();
      AppFeedback.stopRingback();
    });

    return IncomingCallState();
  }

  /// (Re)attach the ring-lifecycle socket handlers. Safe to call any number of
  /// times — it only re-assigns this notifier's own handlers.
  void _registerSocketHandlers() {
    _socketService.onCallInvite = _handleIncomingCall;
    _socketService.onCallAccepted = _handleCallAccepted;
    _socketService.onCallRejected = _handleCallRejected;
    _socketService.onCallEnded = _handleCallEnded;
    // Belt-and-braces for "they joined but it keeps ringing": the moment ANY
    // participant is confirmed joined (socket truth, independent of the
    // call:accepted broadcast), every ring must die.
    _socketService.onCallParticipantJoined = _handleParticipantJoined;
    // Multi-device stop-ring: another device of THIS account answered (or a
    // co-callee answered a group call) — the server broadcasts
    // call:ring-stopped so every still-ringing device silences instantly.
    _socketService.onCallRingStopped = _handleRingStopped;
  }

  /// REDIAL FIX: full ring-session reset. Called by the call screen's hangup
  /// path so a dial that fails or is cancelled can never leave a stale
  /// outbound ringback id + 90s timer behind (the old leak: the ringback id
  /// lingered and suppressed/mis-matched the NEXT dial's stop events).
  void resetSession() {
    stopOutboundRing();
    _ringTimeout?.cancel();
    _ringTimeout = null;
    AppFeedback.stopRingtone();
    if (state.call != null || state.isRinging) {
      state = IncomingCallState();
    }
  }

  // -------------------------------------------------------------------------
  // Outbound ringback (dialing screen calls this right after creating a call)
  // -------------------------------------------------------------------------

  /// Play the ringback loop while waiting for the callee to accept an
  /// OUTBOUND call. Stopped automatically when that call is accepted,
  /// rejected or ended (see the socket handlers below), and by
  /// [stopOutboundRing] when the dialer closes the call screen.
  void startOutboundRing(String callId) {
    // REDIAL FIX: re-assert our handlers — a previous call screen may have
    // overwritten the SocketService slots (or restored them to null).
    _registerSocketHandlers();
    _outboundCallId = callId;
    AppFeedback.startRingback();
    // Safety: never ring back forever — auto-silence after 90s.
    _outboundRingTimeout?.cancel();
    _outboundRingTimeout = Timer(const Duration(seconds: 90), stopOutboundRing);
  }

  void stopOutboundRing() {
    _outboundRingTimeout?.cancel();
    _outboundRingTimeout = null;
    _outboundCallId = null;
    AppFeedback.stopRingback();
  }

  static String? _callIdFromPayload(dynamic data) {
    if (data is Map) {
      return (data['callId'] ??
              data['callID'] ??
              data['call_id'] ??
              data['id'] ??
              '')
          .toString();
    }
    if (data is String) return data;
    return null;
  }

  /// Build a Call from the flat `call:incoming` socket payload.
  ///
  /// The backend sends `{ callId, callCode, roomId, from, callerName, type, ... }`
  /// — there is no `id` key, so feeding the payload straight into
  /// Call.fromJson produced a call with an EMPTY id: accept/reject emitted
  /// `callId: ''` and joining hit `POST /calls//join` (404). Every incoming
  /// call was unjoinable/unrejectable.
  Call _callFromInvitePayload(Map<String, dynamic> callData) {
    final callId = (callData['callId'] ?? callData['id'] ?? callData['roomId'] ?? '').toString();
    final callCode = (callData['callCode'] ?? callData['call_code'] ?? callId).toString();
    // Fall back to the full call object shape (REST-delivered events).
    if (callData['id'] != null && callData['participants'] is List) {
      return Call.fromJson(callData);
    }
    return Call.fromJson({
      'id': callId,
      'callCode': callCode,
      'type': callData['type'] ?? 'video',
      'status': 'ongoing',
      'isGroupCall': callData['isGroupCall'] ?? false,
      'waitingRoomEnabled': callData['waitingRoomEnabled'] ?? false,
      'recordingEnabled': callData['recordingEnabled'] ?? false,
      'hasPassword': callData['hasPassword'],
      'maxParticipants': callData['maxParticipants'] ?? 10,
    });
  }

  void _handleIncomingCall(dynamic data) {
    try {
      final callData = data is Map ? Map<String, dynamic>.from(data) : <String, dynamic>{};
      final call = _callFromInvitePayload(callData);
      // Prefer a human-readable caller name; `from` is a raw user UUID.
      final fromUserName = (callData['callerName'] ?? callData['fromName'] ?? callData['from'] ?? '')
          .toString();

      // iOS: the native CallKit ring (PushKit VoIP push) owns the incoming
      // call UI. Suppressing the in-app overlay + ringtone here prevents two
      // ringing UIs stacking — CallKit answered/declined events drive the
      // same accept/reject flow through CallKitService.
      if (CallKitService.instance.isOwningCall(call.id)) {
        return;
      }

      _ringTimeout?.cancel();
      state = IncomingCallState(
        call: call,
        fromUserName: fromUserName,
        isRinging: true,
      );

      // Audible + haptic ring (no third-party audio package needed)
      AppFeedback.startRingtone();

      // Auto-dismiss after 45s so the dialog can never ring forever.
      _ringTimeout = Timer(const Duration(seconds: 45), () {
        if (state.isRinging && state.call?.id == call.id) {
          clearIncomingCall();
        }
      });
    } catch (e) {
      debugPrint('Error handling incoming call: $e');
    }
  }

  /// Public entry point for FCM push taps: re-presents the incoming call from
  /// a push payload — e.g. the FCM contract
  /// `{ type:'incoming-call', callId, callType:'audio'|'video', callerName,
  /// callerId, callCode, conversationId? }` or the legacy
  /// `{ type:'incoming_call', call_id, call_code, caller_name, call_type }` —
  /// the same shape the socket `call:incoming` handler receives. Used by
  /// PushNotificationService so tapping the full-screen call notification
  /// shows the Accept/Decline overlay.
  void presentIncomingCall(Map<String, dynamic> payload) {
    // REDIAL FIX: re-assert our handlers for the same reason as
    // startOutboundRing — the ring UI must survive earlier screen teardowns.
    _registerSocketHandlers();
    final data = Map<String, dynamic>.from(payload);
    // Normalize the FCM payload keys onto the socket payload names.
    data['callId'] ??= data['call_id'];
    data['callCode'] ??= data['call_code'];
    data['callerName'] ??= data['caller_name'];
    // The call type is `callType`/`call_type`; the push `type` discriminator
    // ('incoming-call') must NEVER leak in as the call type.
    final callType = (data['callType'] ?? data['call_type'])?.toString();
    data['type'] = (callType == 'audio' || callType == 'video')
        ? callType
        : 'video';
    _handleIncomingCall(data);
  }

  bool _matchesCurrentCall(dynamic data) {
    final current = state.call;
    if (current == null) return false;
    if (data is Map) {
      final callId = (data['callId'] ??
              data['callID'] ??
              data['call_id'] ??
              data['id'] ??
              '')
          .toString();
      if (callId.isNotEmpty) {
        if (callId == current.id) return true;
        // ring-stopped/ended broadcasts may only carry the call CODE — the
        // ringing device may know the call by its code (push payloads).
        final callCode = (data['callCode'] ?? data['call_code'] ?? '').toString();
        if (callCode.isNotEmpty && callCode == current.callCode) return true;
        return false;
      }
    }
    if (data is String && data.isNotEmpty) return data == current.id;
    return false;
  }

  /// Any confirmed participant join means the call is ALIVE — silence every
  /// ring (incoming ring + outbound ringback) and drop the dialog. This is
  /// the safety net that guarantees "users joined but the call kept ringing"
  /// can never happen again, even if call:accepted is lost.
  void _handleParticipantJoined(dynamic data) {
    final joinedCallId = _callIdFromPayload(data);
    final matchesCurrent = joinedCallId != null && joinedCallId.isNotEmpty;

    // Outbound dialing: the join IS the answer.
    if (_outboundCallId != null && joinedCallId == _outboundCallId) {
      stopOutboundRing();
    }

    if ((matchesCurrent && joinedCallId == state.call?.id) ||
        (state.isRinging && joinedCallId == state.call?.id)) {
      _ringTimeout?.cancel();
      AppFeedback.stopRingtone();
      state = IncomingCallState();
    }
  }

  void _handleCallAccepted(dynamic data) {
    // Outbound: the callee accepted OUR call — drop the ringback.
    final acceptedCallId = _callIdFromPayload(data);
    if (_outboundCallId != null && acceptedCallId == _outboundCallId) {
      stopOutboundRing();
    }

    // Incoming: someone accepted (or the caller's own accept echo came back) —
    // stop ringing and drop the dialog.
    if (_matchesCurrentCall(data)) {
      _ringTimeout?.cancel();
      AppFeedback.stopRingtone();
      state = IncomingCallState();
    }
  }

  void _handleCallRejected(dynamic data) {
    // Outbound: the callee declined — stop the ringback.
    final rejectedCallId = _callIdFromPayload(data);
    if (_outboundCallId != null && rejectedCallId == _outboundCallId) {
      stopOutboundRing();
    }

    if (_matchesCurrentCall(data)) {
      _ringTimeout?.cancel();
      AppFeedback.stopRingtone();
      state = IncomingCallState();
    }
  }

  /// `call:ring-stopped` — the server fires this when someone ELSE answered
  /// (another device of this account, or a co-callee of a group call) or the
  /// account rejected elsewhere. Every still-ringing device silences and
  /// drops the overlay immediately instead of ringing the full 45s window.
  void _handleRingStopped(dynamic data) {
    // If THIS device is the one that answered, the accept flow already owns
    // the UI — the ringing state is gone anyway.
    if (_matchesCurrentCall(data)) {
      _ringTimeout?.cancel();
      AppFeedback.stopRingtone();
      state = IncomingCallState();
    }
    if (_outboundCallId != null) {
      final stoppedId = _callIdFromPayload(data);
      if (stoppedId == _outboundCallId) stopOutboundRing();
    }
  }

  void _handleCallEnded(dynamic data) {
    // Outbound: the call we were dialing was ended before we joined.
    final endedCallId = _callIdFromPayload(data);
    if (_outboundCallId != null && endedCallId == _outboundCallId) {
      stopOutboundRing();
    }

    // IMPORTANT: only act on the RINGING state here. Once the user has
    // accepted and entered the room, VideoCallScreen owns the `call:ended`
    // UX (it registers its own handler that tears the mediasoup room down);
    // wiping provider state here would double-handle the event and fight
    // with the screen. While ringing (no screen mounted), an ended call is a
    // missed call: stop the ring, blip, and clear the dialog.
    if (!state.isRinging) return;
    if (!_matchesCurrentCall(data)) return;
    _ringTimeout?.cancel();
    AppFeedback.stopRingtone();
    AppFeedback.playCallEndedSound();
    state = IncomingCallState();
  }

  /// Accept the incoming call. Emits `call:accept`, clears the ringing state
  /// immediately (so the overlay disappears), and best-effort marks the
  /// participant as joined via REST. Never throws — navigation continues
  /// regardless of REST failures.
  ///
  /// Returns the provider credentials attached to the join response (when the
  /// backend routes the room through its secondary provider), null otherwise.
  Future<Map<String, dynamic>?> acceptCall(Call call) async {
    _ringTimeout?.cancel();
    AppFeedback.stopRingtone();
    try {
      // callCode rides along so the backend's ring-stopped fan-out can be
      // matched by EITHER id on the other devices (personal vs business app
      // ring the same account — the loser must stop the instant one accepts).
      _socketService.emitCallAccept({'callId': call.id, 'callCode': call.callCode});
    } catch (e) {
      debugPrint('Error emitting call accept: $e');
    }
    state = IncomingCallState();
    try {
      final response = await _apiService.joinCall(call.id);
      final data = response.data['data'];
      final calling = data is Map ? data['calling'] : null;
      return calling is Map ? Map<String, dynamic>.from(calling) : null;
    } on DioException catch (e) {
      // "CALL NOT FOUND" FIX: rings that arrived via push may carry the call
      // CODE instead of the UUID. If the REST join 404s, resolve by code
      // explicitly and retry with the real UUID — accepting must never
      // dead-end on "call not found".
      if (e.response?.statusCode != 404) {
        debugPrint('Non-fatal: REST joinCall failed while accepting: $e');
        return null;
      }
      try {
        final code = call.callCode.isNotEmpty ? call.callCode : call.id;
        final byCode = await _apiService.getCallByCode(code);
        final d = byCode.data is Map ? byCode.data['data'] : null;
        final realId = d is Map ? (d['id'] ?? '').toString() : '';
        if (realId.isEmpty) return null;
        if (realId != call.id) {
          // Re-announce the accept with the canonical id so the OTHER app /
          // device (personal vs business) stops ringing immediately.
          try {
            _socketService.emitCallAccept({'callId': realId, 'callCode': code});
          } catch (_) {}
        }
        final response = await _apiService.joinCall(realId);
        final data = response.data['data'];
        final calling = data is Map ? data['calling'] : null;
        return calling is Map ? Map<String, dynamic>.from(calling) : null;
      } catch (e2) {
        debugPrint('Non-fatal: join-by-code fallback failed: $e2');
        return null;
      }
    } catch (e) {
      debugPrint('Non-fatal: REST joinCall failed while accepting: $e');
      return null;
    }
  }

  Future<void> rejectCall(Call call) async {
    _ringTimeout?.cancel();
    AppFeedback.stopRingtone();
    try {
      _socketService.emitCallReject({'callId': call.id});
    } catch (e) {
      debugPrint('Error emitting call reject: $e');
    }
    state = IncomingCallState();
  }

  void clearIncomingCall() {
    _ringTimeout?.cancel();
    AppFeedback.stopRingtone();
    state = IncomingCallState();
  }

  /// Dismiss the ringing overlay ONLY if the matching call is the one currently
  /// presented. Used by the `call-cancelled` push (caller hung up while the
  /// callee's device was still ringing) so a NEW incoming call that arrives
  /// right after is never swallowed.
  void dismissIfCurrent(String callId) {
    if (callId.isEmpty) return;
    if (state.call?.id != callId) return;
    _ringTimeout?.cancel();
    AppFeedback.stopRingtone();
    state = IncomingCallState();
  }
}
