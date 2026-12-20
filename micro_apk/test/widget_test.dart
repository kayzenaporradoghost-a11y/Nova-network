import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:micro_apk/main.dart';
import 'package:micro_apk/design/void_design_system.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    VoidDesignSystem.skin.value = 'void';
    VoidDesignSystem.accent.value = VoidDesignSystem.neon;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (call) async => '/tmp/network_test');
  });

  testWidgets('NETWORK opens the rebuilt operations workspace', (tester) async {
    await tester.pumpWidget(const MicroApp());
    await tester.pump();
    expect(find.byType(MaterialApp), findsOneWidget);
    expect(find.byType(Scaffold), findsOneWidget);
    expect(find.text('NET work'), findsOneWidget);
    expect(find.text('Como posso ajudar?'), findsOneWidget);
    expect(find.text('Converse com a NIZY…'), findsOneWidget);
    expect(find.text('CHAT AO VIVO · TEXTO E VOZ'), findsOneWidget);
  });

  test('light theme uses dark foreground on light surfaces', () {
    VoidDesignSystem.skin.value = 'light';
    final theme = VoidDesignSystem.theme;
    expect(theme.brightness, Brightness.light);
    expect(theme.colorScheme.onSurface.computeLuminance(), lessThan(0.2));
    expect(theme.scaffoldBackgroundColor.computeLuminance(), greaterThan(0.8));
    expect(theme.colorScheme.onPrimary.computeLuminance(), lessThan(0.2));
  });

  test('dark theme uses light foreground on dark surfaces', () {
    VoidDesignSystem.skin.value = 'void';
    final theme = VoidDesignSystem.theme;
    expect(theme.brightness, Brightness.dark);
    expect(theme.colorScheme.onSurface.computeLuminance(), greaterThan(0.8));
    expect(theme.scaffoldBackgroundColor.computeLuminance(), lessThan(0.02));
  });

  test('button foreground follows accent luminance', () {
    VoidDesignSystem.skin.value = 'void';
    VoidDesignSystem.accent.value = const Color(0xFFEAF2FF);
    expect(VoidDesignSystem.theme.colorScheme.onPrimary.computeLuminance(), lessThan(0.2));
    VoidDesignSystem.accent.value = const Color(0xFF252525);
    expect(VoidDesignSystem.theme.colorScheme.onPrimary.computeLuminance(), greaterThan(0.8));
  });
}
