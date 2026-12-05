import 'dart:async';
import 'dart:ui' as ui show Codec, FrameInfo;

import 'package:cached_network_image_ce/src/gif_frame_duration.dart';
import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/scheduler.dart' as scheduler show timeDilation;

/// Slows down animations by this factor to help in development.
double get timeDilation => _timeDilation;
double _timeDilation = 1;

const _maxSkippedFramesPerDecodeChain = 4;

const _resyncThreshold = Duration(milliseconds: 100);

/// An ImageStreamCompleter with support for loading multiple images.
class MultiImageStreamCompleter extends ImageStreamCompleter {
  /// The constructor to create an MultiImageStreamCompleter. The [codec]
  /// should be a stream with the images that should be shown. The
  /// [chunkEvents] should indicate the [ImageChunkEvent]s of the first image
  /// to show.
  MultiImageStreamCompleter({
    required Stream<ui.Codec> codec,
    required double scale,
    Stream<ImageChunkEvent>? chunkEvents,
    InformationCollector? informationCollector,
    this.minimumGifFrameDuration = const Duration(milliseconds: 100),
    this.animate = true,
  })  : _informationCollector = informationCollector,
        _scale = scale {
    codec.listen(
      (event) {
        if (__disposed) {
          // A codec that finishes loading after the image is gone has no one
          // to show it to.
          event.dispose();
          return;
        }
        if (_timer != null) {
          // A previously buffered codec was never decoded from; drop it.
          _nextImageCodec?.dispose();
          _nextImageCodec = event;
        } else {
          // A codec still buffered here lost its timer when the last listener
          // left. It is older than this one and must not be switched in later.
          _nextImageCodec?.dispose();
          _nextImageCodec = null;
          _handleCodecReady(event);
        }
      },
      onError: (Object error, StackTrace stack) {
        reportError(
          context: ErrorDescription('resolving an image codec'),
          exception: error,
          stack: stack,
          informationCollector: informationCollector,
          silent: true,
        );
      },
    );
    if (chunkEvents != null) {
      _chunkSubscription = chunkEvents.listen(
        reportImageChunkEvent,
        onError: (Object error, StackTrace stack) {
          reportError(
            context: ErrorDescription('loading an image'),
            exception: error,
            stack: stack,
            informationCollector: informationCollector,
            silent: true,
          );
        },
      );
    }
  }

  ui.Codec? _codec;
  ui.Codec? _nextImageCodec;
  final double _scale;
  final InformationCollector? _informationCollector;

  /// The minimum frame duration applied to GIF images when decoded frame
  /// durations are extremely short.
  ///
  /// Defaults to 100ms.
  final Duration minimumGifFrameDuration;

  /// Whether multi-frame images, such as GIFs, play automatically.
  ///
  /// When false only the first frame is decoded and emitted; the image is
  /// frozen there. Defaults to true.
  final bool animate;

  ui.FrameInfo? _nextFrame;

  // When the current was first shown.
  Duration? _shownTimestamp;

  // The requested duration for the current frame;
  Duration? _frameDuration;

  // How many frames have been emitted so far.
  int _framesEmitted = 0;
  Timer? _timer;

  Duration? _lastAppFrameTimestamp;
  DateTime? _lastAppFrameClock;
  StreamSubscription<ImageChunkEvent>? _chunkSubscription;

  // Used to guard against registering multiple _handleAppFrame callbacks for the same frame.
  bool _frameCallbackScheduled = false;

  // The codecs with a `getNextFrame()` call currently awaiting a result. A
  // codec that is replaced mid-decode stays here until its decode returns, so
  // a superseded codec finishing cannot make the current codec look idle, and
  // the pending decode is known to be that codec's last user.
  final _decodingCodecs = <ui.Codec>{};

  /// We must avoid disposing a completer if it never had a listener, even
  /// if all [keepAlive] handles get disposed.
  bool __hadAtLeastOneListener = false;

  bool __disposed = false;

  void _switchToNewCodec() {
    _timer = null;
    // Clear the buffer first: a listener reached from the decode below can
    // dispose the completer, which must not dispose this codec a second time.
    final codec = _nextImageCodec!;
    _nextImageCodec = null;
    _handleCodecReady(codec);
  }

  void _handleCodecReady(ui.Codec codec) {
    final previousCodec = _codec;
    _codec = codec;
    _framesEmitted = 0;
    if (!animate || codec.frameCount == 1) {
      // A paused image has no cycle to keep in step with, so the incoming
      // codec's first frame is a first frame again. Leaving the outgoing
      // codec's timing in place would hold the replacement back for up to a
      // frame duration and arm a timer that nothing in the paused lifecycle
      // ever clears, stranding every codec that follows. A single-frame codec
      // has no cycle either, and its retained frame is replayed through
      // `_handleAppFrame`, which would otherwise wait out the old timing.
      _frameDuration = null;
      _shownTimestamp = null;
    }

    if (previousCodec != null &&
        previousCodec != codec &&
        !_decodingCodecs.contains(previousCodec)) {
      // Nothing is decoding from the outgoing codec, so it can be released
      // here. If a decode is still pending it owns the disposal instead, as
      // disposing a codec with a frame in flight would fail that decode.
      previousCodec.dispose();
    }

    if (hasListeners) {
      _decodeNextFrameAndSchedule();
    } else {
      // A frame retained for a departed listener belongs to the outgoing codec
      // and must not be shown in place of the replacement.
      _nextFrame?.image.dispose();
      _nextFrame = null;
    }
  }

  void _handleAppFrame(Duration timestamp) {
    _frameCallbackScheduled = false;
    if (!hasListeners) return;
    final nextFrame = _nextFrame;
    if (nextFrame == null) {
      // A replacement codec started a new decode after this callback was
      // scheduled, releasing the frame it was scheduled to emit. The new
      // decode schedules a callback of its own.
      return;
    }
    if (_isFirstFrame() || _hasFrameDurationPassed(timestamp)) {
      // Take the frame before `_emitFrame`, which notifies listeners
      // synchronously: a listener that re-adds itself from that callback can
      // start a decode, whose prologue would otherwise release the frame still
      // being read here.
      _nextFrame = null;
      final frameDuration = _clampedDuration(nextFrame);
      _shownTimestamp = _nextShownTimestamp(timestamp, frameDuration);
      _frameDuration = frameDuration;
      _lastAppFrameTimestamp = timestamp;
      _lastAppFrameClock = clock.now();
      _emitFrame(ImageInfo(image: nextFrame.image.clone(), scale: _scale));
      nextFrame.image.dispose();
      if (__disposed) {
        // A listener removed itself from the emit callback and took the
        // completer with it; the codecs are already released.
        return;
      }
      if (_framesEmitted % _codec!.frameCount == 0 && _nextImageCodec != null) {
        _switchToNewCodec();
      } else if (_codec!.frameCount == 1) {
        // A replayed single frame has nothing further to decode, whatever the
        // codec's repetition count. No later frame will switch to a buffered
        // codec either, so a timer left set here would hold back replacements.
        // Its timing has no cycle to continue, so a replacement animation
        // starts fresh instead of waiting out this frame's duration.
        _timer = null;
        _frameDuration = null;
        _shownTimestamp = null;
      } else {
        final completedCycles = _framesEmitted ~/ _codec!.frameCount;
        if (_codec!.repetitionCount == -1 ||
            completedCycles <= _codec!.repetitionCount) {
          _decodeNextFrameAndSchedule();
        } else {
          // The last loop has ended and no later frame will switch to a
          // buffered codec, so a timer left set here would hold back
          // replacements.
          _timer = null;
        }
      }
      return;
    }
    final delay = _frameDuration! - (timestamp - _shownTimestamp!);
    _timer = Timer(delay * timeDilation, _scheduleAppFrame);
  }

  bool _isFirstFrame() {
    return _frameDuration == null;
  }

  bool _hasFrameDurationPassed(Duration timestamp) {
    return timestamp - _shownTimestamp! >= _frameDuration!;
  }

  // Anchoring to the app frame rounds every frame up to a vsync and slows
  // playback (https://github.com/flutter/flutter/issues/24804).
  Duration _nextShownTimestamp(Duration timestamp, Duration frameDuration) {
    final shownTimestamp = _shownTimestamp;
    final previousDuration = _frameDuration;
    if (_framesEmitted == 0 ||
        _lastAppFrameTimestamp == null ||
        shownTimestamp == null ||
        previousDuration == null) {
      return timestamp;
    }
    final deadline = shownTimestamp + previousDuration;
    if (timestamp - deadline > frameDuration + _resyncThreshold) {
      return timestamp;
    }
    return deadline;
  }

  bool _shouldSkipFrame(
    ui.Codec codec,
    Duration duration,
    Duration decodeDuration,
  ) {
    final lastAppFrame = _lastAppFrameTimestamp;
    final lastAppFrameClock = _lastAppFrameClock;
    final shownTimestamp = _shownTimestamp;
    final frameDuration = _frameDuration;
    if (!animate ||
        !hasListeners ||
        _framesEmitted == 0 ||
        (_framesEmitted + 1) % codec.frameCount == 0 ||
        lastAppFrame == null ||
        lastAppFrameClock == null ||
        shownTimestamp == null ||
        frameDuration == null) {
      return false;
    }
    if (decodeDuration >= duration) {
      return false;
    }
    final now = lastAppFrame + _frameTimeSince(lastAppFrameClock);
    return now >= shownTimestamp + frameDuration + duration;
  }

  Duration _frameTimeSince(DateTime start) =>
      clock.now().difference(start) * (1 / scheduler.timeDilation);

  Duration _clampedDuration(ui.FrameInfo frame) => clampGifFrameDuration(
        frame.duration,
        minimumGifFrameDuration: minimumGifFrameDuration,
      );

  Future<void> _decodeNextFrameAndSchedule() async {
    if (!animate && _framesEmitted > 0) {
      // Paused: the current codec has shown its first frame and nothing more
      // should be decoded from it, including when a listener is re-added.
      return;
    }
    final codec = _codec!;
    if (_decodingCodecs.contains(codec)) {
      // A decode of this codec is already pending. A second concurrent decode
      // would emit two frames that dispose each other's image.
      return;
    }

    // This will be null if we gave it away. If not, it's still ours and it
    // must be disposed of.
    _nextFrame?.image.dispose();
    _nextFrame = null;
    for (var skipped = 0;; skipped++) {
      final decodeStart = clock.now();
      ui.FrameInfo? frame;
      _decodingCodecs.add(codec);
      try {
        frame = await codec.getNextFrame();
      } on Object catch (exception, stack) {
        reportError(
          context: ErrorDescription('resolving an image frame'),
          exception: exception,
          stack: stack,
          informationCollector: _informationCollector,
          silent: true,
        );
      } finally {
        _decodingCodecs.remove(codec);
      }

      if (_codec != codec) {
        // A newer codec was installed while this frame was decoding. The frame
        // belongs to the old codec and must not be emitted under the new one,
        // and this decode was the outgoing codec's last user, so it performs
        // the disposal that `_handleCodecReady` deferred.
        frame?.image.dispose();
        codec.dispose();
        return;
      }
      if (frame == null) {
        // The decode failed and was already reported. Nothing further is
        // scheduled, so a timer left set here would hold back replacements,
        // and no cycle end will switch to a codec already buffered.
        _timer?.cancel();
        _timer = null;
        if (_nextImageCodec != null) _switchToNewCodec();
        return;
      }
      final duration = _clampedDuration(frame);
      if (skipped == _maxSkippedFramesPerDecodeChain ||
          !_shouldSkipFrame(codec, duration, _frameTimeSince(decodeStart))) {
        _nextFrame = frame;
        break;
      }
      frame.image.dispose();
      _shownTimestamp = _shownTimestamp! + _frameDuration!;
      _frameDuration = duration;
      _framesEmitted += 1;
    }

    if (codec.frameCount == 1) {
      // ImageStreamCompleter listeners removed while waiting for next frame to
      // be decoded.
      // There's no reason to emit the frame without active listeners.
      if (!hasListeners) {
        return;
      }

      // This is not an animated image, just return it and don't schedule more
      // frames.
      // Take the frame before `_emitFrame`, which notifies listeners
      // synchronously: a listener that supplies a replacement codec from that
      // callback would otherwise release the frame still being read here.
      final singleFrame = _nextFrame!;
      _nextFrame = null;
      _emitFrame(ImageInfo(image: singleFrame.image.clone(), scale: _scale));
      singleFrame.image.dispose();
      return;
    }
    _scheduleAppFrame();
  }

  void _scheduleAppFrame() {
    if (_frameCallbackScheduled) {
      return;
    }
    _frameCallbackScheduled = true;
    SchedulerBinding.instance.scheduleFrameCallback(_handleAppFrame);
  }

  void _emitFrame(ImageInfo imageInfo) {
    // Count the frame before setImage, which notifies listeners synchronously:
    // a listener that drops and re-adds itself from that callback must not see
    // a state that claims nothing has been emitted from this codec yet.
    _framesEmitted += 1;
    setImage(imageInfo);
  }

  @override
  void addListener(ImageStreamListener listener) {
    __hadAtLeastOneListener = true;
    // Only decode when nothing has been emitted from the current codec yet, or
    // when the image is animated. Re-decoding an already decoded single-frame
    // codec renders black on the web, where CanvasKit images lazily reference a
    // single shared <img> element that is cleared when the previous frame is
    // disposed.
    if (!hasListeners && _codec != null) {
      if (_nextFrame != null && (!animate || _codec!.frameCount == 1)) {
        // A frame decoded for the departed listener is still in hand. A
        // paused image shows that one rather than decoding again, which
        // would drop it and advance the codec past the frame the image is
        // meant to stop on. A single-frame codec has no other frame, and
        // asking it again after releasing this one fails with "Decoded image
        // has been disposed". An animating image keeps re-decoding, as its
        // held frame is stale by the time a listener returns.
        _scheduleAppFrame();
      } else if (_framesEmitted == 0 || _codec!.frameCount > 1) {
        _decodeNextFrameAndSchedule();
      }
    }
    super.addListener(listener);
  }

  @override
  void removeListener(ImageStreamListener listener) {
    super.removeListener(listener);
    if (!hasListeners) {
      _timer?.cancel();
      _timer = null;
      _lastAppFrameTimestamp = null;
      __maybeDispose();
    }
  }

  int __keepAliveHandles = 0;

  @override
  ImageStreamCompleterHandle keepAlive() {
    final delegateHandle = super.keepAlive();
    return _MultiImageStreamCompleterHandle(this, delegateHandle);
  }

  void __maybeDispose() {
    if (!__hadAtLeastOneListener ||
        __disposed ||
        hasListeners ||
        __keepAliveHandles != 0) {
      return;
    }

    __disposed = true;

    _chunkSubscription?.onData(null);
    _chunkSubscription?.cancel();
    _chunkSubscription = null;

    // No listener can return to the retained frame or the codecs now.
    _nextFrame?.image.dispose();
    _nextFrame = null;
    _nextImageCodec?.dispose();
    _nextImageCodec = null;
    final codec = _codec;
    _codec = null;
    if (codec != null && !_decodingCodecs.contains(codec)) {
      // A pending decode sees the codec is no longer current and disposes it
      // when it returns.
      codec.dispose();
    }
  }
}

class _MultiImageStreamCompleterHandle implements ImageStreamCompleterHandle {
  _MultiImageStreamCompleterHandle(this._completer, this._delegateHandle) {
    _completer!.__keepAliveHandles += 1;
  }

  MultiImageStreamCompleter? _completer;
  final ImageStreamCompleterHandle _delegateHandle;

  /// Call this method to signal the [ImageStreamCompleter] that it can now be
  /// disposed when its last listener drops.
  ///
  /// This method must only be called once per object.
  @override
  void dispose() {
    assert(_completer != null);
    assert(_completer!.__keepAliveHandles > 0);
    assert(!_completer!.__disposed);

    _delegateHandle.dispose();

    _completer!.__keepAliveHandles -= 1;
    _completer!.__maybeDispose();
    _completer = null;
  }
}
