import 'package:flutter_test/flutter_test.dart';
import 'package:cybertruck_cluster/main.dart';

void main() {
  testWidgets('Cybertruck cluster smoke test', (WidgetTester tester) async {
    await tester.pumpWidget(const CybertruckClusterApp());
    expect(find.text('CONECTAR BLUETOOTH (BLE)'), findsOneWidget);
  });
}
