import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:mediasoup_client_flutter/mediasoup_client_flutter.dart';

import '../utils/logger.dart';
import 'socket_service.dart';

class RemoteMediaStream {
  final String id;
  final String producerId;
  final String? peerId;
  /// Human display name of the remote participant when the engine can provide
  /// it (LiveKit carries the join-token name; MediaSoup resolves it via the
  /// room roster). Feeds the call-screen tile names — without it every peer
  /// rendered as "Guest XXXX" even between two registered users.
  final String? participantName;
  final String kind;
  final String? source;
  final MediaStream stream;

  RemoteMediaStream({
    required this.id,
    required this.producerId,
    required this.kind,
    required this.stream,
    this.peerId,
    this.participantName,
    this.source,
  });
}

class MediasoupRoomService {
  MediasoupRoomService({
    required this.roomId,
    required this.socket,
    required this.produceVideo,
    required this.produceAudio,
    this.onRemoteStream,
    this.onRemoteStreamRemoved,
    this.onConnectionStateChanged,
    this.onScreenShareStarted,
    this.onScreenShareStopped,
  });

  final String roomId;
  final SocketService socket;
  final bool produceVideo;
  final bool produceAudio;
  final void Function(RemoteMediaStream stream)? onRemoteStream;
  /// Called when a remote producer was closed (peer left/stopped sharing) —
  /// carries the consumer id of the affected remote stream so the UI can drop
  /// the matching tile.
  final void Function(String consumerId)? onRemoteStreamRemoved;
  final void Function(String state)? onConnectionStateChanged;
  final void Function(MediaStream stream)? onScreenShareStarted;
  final void Function()? onScreenShareStopped;

  MediaStream? get screenStream => _screenStream;

  final Device _device = Device();
  final Map<String, Producer> _producers = {};
  final Map<String, Consumer> _consumers = {};

  /// peerId → display name cache. The mediasoup consume ack carries the
  /// producing peer's identity (`peerName`) but the vendored Consumer object
  /// does not surface it — cache it here so remote tiles show REAL names
  /// instead of "Guest XXXX".
  final Map<String, String> peerNames = {};

  String? nameForPeer(String? peerId) {
    if (peerId == null || peerId.isEmpty) return null;
    final name = peerNames[peerId];
    return (name != null && name.isNotEmpty) ? name : null;
  }

  Transport? _sendTransport;
  Transport? _recvTransport;
  MediaStream? localStream;
  MediaStream? _screenStream;
  Producer? _screenProducer;
  void Function(dynamic)? _previousNewProducerHandler;
  void Function(dynamic)? _previousProducerClosedHandler;
  bool _started = false;

  Future<void> start() async {
    if (_started) return;
    _started = true;

    _previousNewProducerHandler = socket.onMediasoupNewProducer;
    socket.onMediasoupNewProducer = _handleNewProducer;
    _previousProducerClosedHandler = socket.onMediasoupProducerClosed;
    socket.onMediasoupProducerClosed = _handleProducerClosed;

    final routerResponse = await socket.mediasoupGetRouterRtpCapabilities(roomId: roomId);
    final routerCapabilities = _payload(routerResponse)['rtpCapabilities'] ?? routerResponse;
    await _device.load(
      routerRtpCapabilities: RtpCapabilities.fromMap(
        Map<String, dynamic>.from(routerCapabilities as Map),
      ),
    );

    await _createTransports();
    await _startLocalMedia();
    // Late-joiner discovery: consume producers that already exist in the room.
    // Without this a joiner never sees/hears participants who joined earlier.
    await _consumeExistingProducers();
  }

  Future<void> stop() async {
    socket.onMediasoupNewProducer = _previousNewProducerHandler;
    socket.onMediasoupProducerClosed = _previousProducerClosedHandler;

    for (final producer in _producers.values) {
      producer.close();
    }
    for (final consumer in _consumers.values) {
      await consumer.close();
    }
    await _sendTransport?.close();
    await _recvTransport?.close();
    // REDIAL FIX: hard-stop the local mic/camera tracks before disposing the
    // stream. dispose() alone does NOT stop the underlying capture — the
    // camera/mic could stay held after hangup, and the NEXT call's
    // getUserMedia then failed with "unable to connect media" (the second
    // half of the cannot-call-again symptom). Mirrors the screen-share
    // teardown below.
    for (final track in localStream?.getTracks() ?? <MediaStreamTrack>[]) {
      try {
        await track.stop();
      } catch (_) {}
    }
    await localStream?.dispose();
    await _screenStream?.dispose();

    _producers.clear();
    _consumers.clear();
    _sendTransport = null;
    _recvTransport = null;
    localStream = null;
    _started = false;
  }

  Future<void> setAudioEnabled(bool enabled) async {
    for (final track in localStream?.getAudioTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = enabled;
    }
    // Tell mediasoup as well: pausing the producer stops RTP frames instead
    // of relying on a silent/empty track stream (remote sees a paused mic).
    for (final producer in _producers.values
        .where((p) => p.source == 'microphone')
        .toList()) {
      try {
        if (enabled) {
          producer.resume();
        } else {
          producer.pause();
        }
      } catch (e) {
        Logger.error(
            'Error ${enabled ? "resuming" : "pausing"} microphone producer: $e');
      }
    }
  }

  Future<void> setVideoEnabled(bool enabled) async {
    for (final track in localStream?.getVideoTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = enabled;
    }
    // Pause/resume the webcam producer so the remote side gets mediasoup's
    // paused state — toggling ONLY track.enabled leaves the producer live
    // and some devices report the camera as stuck afterwards.
    for (final producer in _producers.values
        .where((p) => p.source == 'webcam')
        .toList()) {
      try {
        if (enabled) {
          producer.resume();
        } else {
          producer.pause();
        }
      } catch (e) {
        Logger.error(
            'Error ${enabled ? "resuming" : "pausing"} webcam producer: $e');
      }
    }
  }

  Future<void> switchCamera() async {
    for (final track in localStream?.getVideoTracks() ?? <MediaStreamTrack>[]) {
      // Helper.switchCamera can hang on some devices (notably with the track
      // disabled or a busy capture pipeline) — bound it so the caller's
      // guard/timeout can recover the UI.
      await Helper.switchCamera(track).timeout(const Duration(seconds: 8));
    }
  }

  Future<void> startScreenShare() async {
    if (_screenProducer != null) return;
    final sendTransport = _sendTransport;
    if (sendTransport == null) return;

    _screenStream = await navigator.mediaDevices.getDisplayMedia({
      'audio': false,
      'video': true,
    });

    final track = _screenStream!.getVideoTracks().first;
    sendTransport.produce(
      stream: _screenStream!,
      track: track,
      source: 'screen',
      appData: {'source': 'screen'},
    );
    onScreenShareStarted?.call(_screenStream!);
  }

  Future<void> stopScreenShare() async {
    for (final producer in _producers.values.where((p) => p.source == 'screen').toList()) {
      producer.close();
      _producers.remove(producer.id);
    }
    for (final track in _screenStream?.getTracks() ?? <MediaStreamTrack>[]) {
      await track.stop();
    }
    await _screenStream?.dispose();
    _screenStream = null;
    _screenProducer = null;
    onScreenShareStopped?.call();
  }

  Future<void> _createTransports() async {
    final sendInfo = _payload(await socket.mediasoupCreateWebRtcTransport({'roomId': roomId}));
    final recvInfo = _payload(await socket.mediasoupCreateWebRtcTransport({'roomId': roomId}));

    late final Transport sendTransport;
    sendTransport = _device.createSendTransportFromMap(
      sendInfo,
      producerCallback: (Producer producer) {
        _producers[producer.id] = producer;
        if (producer.source == 'screen') {
          _screenProducer = producer;
        }
      },
    );
    _wireTransport(sendTransport);
    sendTransport.on('produce', (Map data) async {
      try {
        final response = _payload(await socket.mediasoupProduce({
          'transportId': sendTransport.id,
          'kind': data['kind'],
          'rtpParameters': data['rtpParameters'].toMap(),
          'roomId': roomId,
          'appData': data['appData'],
        }));
        data['callback'](response['id']);
      } catch (error) {
        data['errback'](error);
      }
    });

    final recvTransport = _device.createRecvTransportFromMap(
      recvInfo,
      consumerCallback: (Consumer consumer) {
        _consumers[consumer.id] = consumer;
        onRemoteStream?.call(RemoteMediaStream(
          id: consumer.id,
          producerId: consumer.producerId,
          peerId: consumer.peerId,
          participantName: nameForPeer(consumer.peerId),
          kind: consumer.kind ?? 'video',
          source: consumer.appData['source']?.toString(),
          stream: consumer.stream,
        ));
      },
    );
    _wireTransport(recvTransport);

    _sendTransport = sendTransport;
    _recvTransport = recvTransport;
  }

  void _wireTransport(Transport transport) {
    transport.on('connect', (Map data) async {
      try {
        await socket.mediasoupConnectWebRtcTransport({
          'transportId': transport.id,
          'dtlsParameters': data['dtlsParameters'].toMap(),
          'roomId': roomId,
        });
        data['callback']();
      } catch (error) {
        data['errback'](error);
      }
    });

    transport.on('connectionstatechange', (data) {
      if (data is Map && data['connectionState'] != null) {
        onConnectionStateChanged?.call(data['connectionState'].toString());
      } else {
        onConnectionStateChanged?.call(data.toString());
      }
    });
  }

  Future<void> _startLocalMedia() async {
    localStream = await navigator.mediaDevices.getUserMedia({
      // Explicit AEC/NS/AGC: without echoCancellation the phone's speaker
      // output is re-captured by the mic and every remote participant hears
      // themselves echoed back.
      'audio': produceAudio
          ? {
              'echoCancellation': true,
              'noiseSuppression': true,
              'autoGainControl': true,
            }
          : false,
      'video': produceVideo
          ? {
              'facingMode': 'user',
              'mandatory': {
                'minWidth': '640',
                'minHeight': '360',
                'minFrameRate': '24',
              },
            }
          : false,
    });

    if (produceAudio) {
      for (final track in localStream!.getAudioTracks()) {
        _sendTransport?.produce(
          stream: localStream!,
          track: track,
          source: 'microphone',
        );
      }
    }

    if (produceVideo) {
      for (final track in localStream!.getVideoTracks()) {
        _sendTransport?.produce(
          stream: localStream!,
          track: track,
          source: 'webcam',
        );
      }
    }
  }

  Future<void> _handleNewProducer(dynamic data) async {
    final payload = _payload(data);
    final producerId = payload['producerId']?.toString();
    if (producerId == null || _consumers.values.any((c) => c.producerId == producerId)) {
      return;
    }
    await consumeProducer(producerId, kind: payload['kind']?.toString());
  }

  /// A remote producer was closed (peer left, stopped camera/mic/screen).
  /// Close every consumer of that producer and tell the UI to drop the tiles.
  Future<void> _handleProducerClosed(dynamic data) async {
    final payload = _payload(data);
    final producerId = payload['producerId']?.toString();
    if (producerId == null) return;

    final affected = _consumers.values
        .where((c) => c.producerId == producerId)
        .toList(growable: false);
    for (final consumer in affected) {
      _consumers.remove(consumer.id);
      try {
        await consumer.close();
      } catch (_) {}
      onRemoteStreamRemoved?.call(consumer.id);
    }
  }

  Future<void> _consumeExistingProducers() async {
    try {
      final response = _payload(await socket.mediasoupGetProducers({'roomId': roomId}));
      final producers = response['producers'];
      if (producers is! List) return;
      for (final entry in producers) {
        if (entry is! Map) continue;
        final producerId = entry['producerId']?.toString() ?? entry['id']?.toString();
        if (producerId == null) continue;
        if (_consumers.values.any((c) => c.producerId == producerId)) continue;
        await consumeProducer(
          producerId,
          kind: entry['kind']?.toString(),
        );
      }
    } catch (error) {
      Logger.error('Error fetching existing mediasoup producers: $error');
    }
  }

  Future<void> consumeProducer(String producerId, {String? kind}) async {
    final recvTransport = _recvTransport;
    if (recvTransport == null) return;

    try {
      final response = _payload(await socket.mediasoupConsume({
        'transportId': recvTransport.id,
        'producerId': producerId,
        'rtpCapabilities': _device.rtpCapabilities.toMap(),
        'roomId': roomId,
      }));

      final consumerId = response['id']?.toString();
      if (consumerId == null) return;

      // Cache the producing peer's display name (server consumes ack carries
      // peerId + peerName) BEFORE the transport fires the consumer callback —
      // the callback reads it to label the remote tile.
      final peerId = response['peerId']?.toString() ?? response['userId']?.toString() ?? '';
      final peerName = response['peerName']?.toString() ?? '';
      if (peerId.isNotEmpty && peerName.isNotEmpty) {
        peerNames[peerId] = peerName;
      }

      recvTransport.consume(
        id: consumerId,
        producerId: response['producerId']?.toString() ?? producerId,
        peerId: response['peerId']?.toString() ?? response['userId']?.toString() ?? '',
        kind: _mediaKind(response['kind']?.toString() ?? kind ?? 'video'),
        appData: response['appData'] is Map
            ? Map<String, dynamic>.from(response['appData'] as Map)
            : <String, dynamic>{},
        rtpParameters: RtpParameters.fromMap(
          Map<String, dynamic>.from(response['rtpParameters'] as Map),
        ),
      );

      await socket.mediasoupResume({
        'consumerId': consumerId,
        'roomId': roomId,
      });
    } catch (error) {
      Logger.error('Error consuming mediasoup producer $producerId: $error');
      if (kDebugMode) rethrow;
    }
  }

  RTCRtpMediaType _mediaKind(String kind) {
    return kind == 'audio'
        ? RTCRtpMediaType.RTCRtpMediaTypeAudio
        : RTCRtpMediaType.RTCRtpMediaTypeVideo;
  }

  Map<String, dynamic> _payload(dynamic value) {
    if (value is Map) {
      final map = Map<String, dynamic>.from(value);
      final data = map['data'];
      if (data is Map) return Map<String, dynamic>.from(data);
      return map;
    }
    return <String, dynamic>{};
  }
}
