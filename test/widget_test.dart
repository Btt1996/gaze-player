import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:gaze_player/main.dart';

void main() {
  testWidgets('App shows the Gaze Player title', (tester) async {
    // Portrait phone form factor — the layout's design target.
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const GazePlayerApp());
    expect(find.text('Gaze Player'), findsOneWidget);
    expect(find.text('Pick a video to begin'), findsOneWidget);
  });

  test('buildSegments merges runs and labels them', () {
    Sample s(int ms, int count, bool looking) =>
        Sample(Duration(milliseconds: ms), count, looking);
    final segments = buildSegments(
      [
        s(0, 0, false),
        s(500, 0, false),
        s(1000, 1, false),
        s(1500, 1, true),
        s(2000, 2, true),
        s(2500, 2, true),
      ],
      const Duration(seconds: 3),
    );
    expect(segments.length, 4);
    expect(segments[0].kind, SegmentKind.empty);
    expect(segments[0].label, 'Nobody in frame');
    expect(segments[0].end, const Duration(seconds: 1));
    expect(segments[1].label, '1 person — not looking at camera');
    expect(segments[2].label, '1 person — looking at camera');
    expect(segments[3].label, '2 people — one looking at camera');
    expect(segments[3].end, const Duration(seconds: 3));
    expect(segments[3].color, Colors.green);
  });
}
