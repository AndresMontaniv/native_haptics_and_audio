import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:native_haptics_and_audio_example/main.dart';

void main() {
  testWidgets('App shows a loading indicator while initializing', (WidgetTester tester) async {
    await tester.pumpWidget(const ExampleApp());

    // The plugin is a no-op off-device, but the first frame is rendered
    // before initialize() resolves either way.
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
  });
}
