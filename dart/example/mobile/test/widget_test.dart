import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile/main.dart';

void main() {
  testWidgets('rejects incomplete IDs before opening the native client', (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: ResolverCheck()));
    await tester.enterText(find.byType(TextField), 'invalid');
    expect(find.text('Check stream'), findsOneWidget);
    await tester.tap(find.text('Play stream'));
    await tester.pump();
    expect(find.text('Enter an 11-character video ID.'), findsOneWidget);
  });
}
