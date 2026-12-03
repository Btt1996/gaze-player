import 'dart:io';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';
import 'package:path_provider/path_provider.dart';
import 'package:video_player/video_player.dart';

// ---------------------------------------------------------------------------
// Detection tuning (see README.md in the project root for the full notes).
// ---------------------------------------------------------------------------

/// A sample is taken every 500 ms of video.
const int kSampleIntervalMs = 500;

/// A face counts as facing the lens when |headEulerAngleY| (yaw, left/right
/// turn) and |headEulerAngleX| (pitch, up/down tilt) are both within this
/// many degrees of straight-on.
const double kMaxYawDegrees = 18.0;
const double kMaxPitchDegrees = 18.0;

/// If BOTH eye-open probabilities are reported and both are below this
/// value, the face's eyes count as closed and the face is not "looking".
const double kEyeClosedThreshold = 0.4;

/// Decides whether one detected face is "looking at the camera".
bool faceIsLooking(Face face) {
  final yaw = face.headEulerAngleY;
  final pitch = face.headEulerAngleX;
  // Without a head pose we cannot claim the face is aimed at the lens.
  if (yaw == null || pitch == null) return false;
  if (yaw.abs() > kMaxYawDegrees || pitch.abs() > kMaxPitchDegrees) {
    return false;
  }
  final left = face.leftEyeOpenProbability;
  final right = face.rightEyeOpenProbability;
  if (left != null && right != null) {
    if (left < kEyeClosedThreshold && right < kEyeClosedThreshold) {
      return false;
    }
  }
  return true;
}

// ---------------------------------------------------------------------------
// Data model
// ---------------------------------------------------------------------------

enum SegmentKind { empty, notLooking, looking }

class Sample {
  Sample(this.time, this.faceCount, this.anyLooking);
  final Duration time;
  final int faceCount;
  final bool anyLooking;

  SegmentKind get kind {
    if (faceCount == 0) return SegmentKind.empty;
    return anyLooking ? SegmentKind.looking : SegmentKind.notLooking;
  }
}

class Segment {
  Segment(this.start, this.end, this.kind, this.faceCount);
  final Duration start;
  final Duration end;
  final SegmentKind kind;
  final int faceCount;

  String get label {
    switch (kind) {
      case SegmentKind.empty:
        return 'Nobody in frame';
      case SegmentKind.notLooking:
        return faceCount == 1
            ? '1 person — not looking at camera'
            : '$faceCount people — not looking at camera';
      case SegmentKind.looking:
        return faceCount == 1
            ? '1 person — looking at camera'
            : '$faceCount people — one looking at camera';
    }
  }

  Color get color {
    switch (kind) {
      case SegmentKind.empty:
        return Colors.grey;
      case SegmentKind.notLooking:
        return Colors.orange;
      case SegmentKind.looking:
        return Colors.green;
    }
  }
}

/// Merges consecutive samples that share the same kind AND face count into
/// segments (the count is part of the label, so it is part of the merge key).
List<Segment> buildSegments(List<Sample> samples, Duration videoDuration) {
  final segments = <Segment>[];
  for (final s in samples) {
    if (segments.isNotEmpty &&
        segments.last.kind == s.kind &&
        segments.last.faceCount == s.faceCount) {
      continue; // same run continues; the end is fixed up below
    }
    segments.add(Segment(s.time, s.time, s.kind, s.faceCount));
  }
  for (var i = 0; i < segments.length; i++) {
    final end = (i + 1 < segments.length)
        ? segments[i + 1].start
        : (samples.last.time +
            const Duration(milliseconds: kSampleIntervalMs));
    segments[i] = Segment(
      segments[i].start,
      end > videoDuration ? videoDuration : end,
      segments[i].kind,
      segments[i].faceCount,
    );
  }
  return segments;
}

String fmtTime(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes % 60;
  final s = d.inSeconds % 60;
  final mm = m.toString().padLeft(2, '0');
  final ss = s.toString().padLeft(2, '0');
  return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
}

// ---------------------------------------------------------------------------
// App
// ---------------------------------------------------------------------------

void main() => runApp(const GazePlayerApp());

class GazePlayerApp extends StatelessWidget {
  const GazePlayerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Gaze Player',
      theme: ThemeData.dark(useMaterial3: true),
      home: const PlayerPage(),
    );
  }
}

class PlayerPage extends StatefulWidget {
  const PlayerPage({super.key});

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  VideoPlayerController? _controller;
  String? _videoPath;
  String? _videoName;

  final FaceDetector _detector = FaceDetector(
    options: FaceDetectorOptions(
      enableClassification: true, // eye-open probabilities
      enableTracking: false,
      performanceMode: FaceDetectorMode.accurate,
      minFaceSize: 0.1,
    ),
  );

  bool _scanning = false;
  bool _scanCancelRequested = false;
  int _samplesDone = 0;
  int _samplesTotal = 0;
  List<Segment> _segments = const [];
  String? _scanMessage;

  @override
  void dispose() {
    _controller?.dispose();
    _detector.close();
    super.dispose();
  }

  Future<void> _pickVideo() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.video,
      allowMultiple: false,
    );
    final path = result?.files.single.path;
    if (path == null) return;

    await _controller?.dispose();
    final controller = VideoPlayerController.file(File(path));
    await controller.initialize();
    controller.addListener(() {
      if (mounted) setState(() {});
    });
    setState(() {
      _controller = controller;
      _videoPath = path;
      _videoName = path.split('/').last;
      _segments = const [];
      _scanMessage = null;
      _samplesDone = 0;
      _samplesTotal = 0;
    });
  }

  Future<void> _scan() async {
    final path = _videoPath;
    final controller = _controller;
    if (path == null || controller == null || _scanning) return;

    setState(() {
      _scanning = true;
      _scanCancelRequested = false;
      _samplesDone = 0;
      _samplesTotal = 0;
      _scanMessage = 'Extracting frames…';
    });

    Directory? framesDir;
    try {
      final tmp = await getTemporaryDirectory();
      framesDir = Directory('${tmp.path}/gaze_frames');
      if (await framesDir.exists()) {
        await framesDir.delete(recursive: true);
      }
      await framesDir.create(recursive: true);

      // One ffmpeg pass: 2 frames per second == one frame every 500 ms.
      // Frame i (0-based, in filename order) corresponds to t = i * 500 ms.
      final command =
          '-y -i "$path" -vf fps=2 -q:v 3 "${framesDir.path}/f%06d.jpg"';
      final session = await FFmpegKit.execute(command);
      final rc = await session.getReturnCode();
      if (!ReturnCode.isSuccess(rc)) {
        throw Exception('Frame extraction failed (ffmpeg code $rc)');
      }

      final frames = framesDir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.jpg'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
      if (frames.isEmpty) throw Exception('No frames could be extracted');

      setState(() {
        _samplesTotal = frames.length;
        _scanMessage = 'Detecting faces…';
      });

      final samples = <Sample>[];
      for (var i = 0; i < frames.length; i++) {
        if (_scanCancelRequested) break;
        final faces = await _detector.processImage(
          InputImage.fromFilePath(frames[i].path),
        );
        var anyLooking = false;
        for (final face in faces) {
          if (faceIsLooking(face)) {
            anyLooking = true;
            break;
          }
        }
        samples.add(Sample(
          Duration(milliseconds: i * kSampleIntervalMs),
          faces.length,
          anyLooking,
        ));
        if (i % 4 == 0 || i == frames.length - 1) {
          setState(() => _samplesDone = i + 1);
        }
      }

      setState(() {
        _segments = buildSegments(samples, controller.value.duration);
        _scanMessage = _scanCancelRequested
            ? 'Scan cancelled — showing partial results'
            : 'Scan complete: ${samples.length} samples, '
                '${_segments.length} segments';
      });
    } catch (e) {
      setState(() => _scanMessage = 'Scan failed: $e');
    } finally {
      if (framesDir != null && await framesDir.exists()) {
        await framesDir.delete(recursive: true);
      }
      setState(() => _scanning = false);
    }
  }

  Segment? _currentSegment(Duration position) {
    for (final seg in _segments) {
      if (position >= seg.start && position < seg.end) return seg;
    }
    return _segments.isEmpty ? null : _segments.last;
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final ready = controller != null && controller.value.isInitialized;
    final position = ready ? controller.value.position : Duration.zero;
    final duration = ready ? controller.value.duration : Duration.zero;
    final current = ready ? _currentSegment(position) : null;

    return Scaffold(
      appBar: AppBar(title: const Text('Gaze Player')),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // --- Player (height-capped so the controls below always fit) ---
          SizedBox(
            height: MediaQuery.of(context).size.height * 0.42,
            child: Container(
              color: Colors.black,
              child: Center(
                child: AspectRatio(
                  aspectRatio: ready ? controller.value.aspectRatio : 16 / 9,
                  child: ready
                      ? VideoPlayer(controller)
                      : const Center(
                          child: Text(
                            'Pick a video to begin',
                            style: TextStyle(color: Colors.white54),
                          ),
                        ),
                ),
              ),
            ),
          ),
          // --- Live status line ------------------------------------------
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            color: Colors.white10,
            child: Text(
              _segments.isEmpty ? 'Not scanned yet' : (current?.label ?? '—'),
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: current?.color ?? Colors.white70,
              ),
            ),
          ),
          // --- Transport controls ----------------------------------------
          if (ready)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Row(
                children: [
                  IconButton(
                    icon: Icon(controller.value.isPlaying
                        ? Icons.pause
                        : Icons.play_arrow),
                    onPressed: () => setState(() {
                      controller.value.isPlaying
                          ? controller.pause()
                          : controller.play();
                    }),
                  ),
                  Text('${fmtTime(position)} / ${fmtTime(duration)}'),
                  Expanded(
                    child: Slider(
                      value: position.inMilliseconds
                          .clamp(0, duration.inMilliseconds)
                          .toDouble(),
                      max: duration.inMilliseconds
                          .toDouble()
                          .clamp(1, double.infinity),
                      onChanged: (v) => controller.seekTo(
                        Duration(milliseconds: v.toInt()),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          // --- Actions -----------------------------------------------------
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.video_library_outlined),
                    label: const Text('Pick video'),
                    onPressed: _scanning ? null : _pickVideo,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton.icon(
                    icon: const Icon(Icons.face_retouching_natural),
                    label: Text(_scanning ? 'Scanning…' : 'Scan video'),
                    onPressed: (ready && !_scanning) ? _scan : null,
                  ),
                ),
                if (_scanning)
                  IconButton(
                    icon: const Icon(Icons.stop_circle_outlined),
                    tooltip: 'Cancel scan',
                    onPressed: () => _scanCancelRequested = true,
                  ),
              ],
            ),
          ),
          if (_videoName != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(
                _videoName!,
                style: const TextStyle(color: Colors.white54, fontSize: 12),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          // --- Scan progress ----------------------------------------------
          if (_scanning || _scanMessage != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (_scanning)
                    LinearProgressIndicator(
                      value: _samplesTotal > 0
                          ? _samplesDone / _samplesTotal
                          : null,
                    ),
                  if (_scanning && _samplesTotal > 0)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text('Sample $_samplesDone of $_samplesTotal'),
                    ),
                  if (_scanMessage != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        _scanMessage!,
                        style: const TextStyle(color: Colors.white70),
                      ),
                    ),
                ],
              ),
            ),
          const Divider(height: 24),
          // --- Segment list --------------------------------------------------
          Expanded(
            child: _segments.isEmpty
                ? const Center(
                    child: Text(
                      'Scan results will appear here',
                      style: TextStyle(color: Colors.white38),
                    ),
                  )
                : ListView.builder(
                    itemCount: _segments.length,
                    itemBuilder: (context, i) {
                      final seg = _segments[i];
                      final isCurrent = current == seg;
                      return ListTile(
                        dense: true,
                        selected: isCurrent,
                        leading:
                            Icon(Icons.circle, size: 12, color: seg.color),
                        title: Text(seg.label),
                        subtitle: Text(
                          '${fmtTime(seg.start)} – ${fmtTime(seg.end)}',
                        ),
                        onTap: () {
                          controller?.seekTo(seg.start);
                          controller?.play();
                        },
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
