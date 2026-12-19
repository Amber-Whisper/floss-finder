import 'package:flutter_test/flutter_test.dart';
import 'package:floss_finder/main.dart';

void main() {
  testWidgets('shows the three main navigation destinations', (tester) async {
    await tester.pumpWidget(const FlossFinderApp());
    await tester.pump();
    expect(find.text('Сканер'), findsOneWidget);
    expect(find.text('Список'), findsOneWidget);
    expect(find.text('Справочник'), findsOneWidget);
  });
}
