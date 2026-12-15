import 'package:flutter_test/flutter_test.dart';
import 'package:obs_lan_display/main.dart';
import 'package:obs_lan_display/updater.dart';

void main() {
  test('App widget instantiates', () {
    const app = ObsLanDisplayApp();
    expect(app, isNotNull);
  });

  test('isNewerSemver compares semantic versions accurately', () {
    expect(isNewerSemver('1.0.1', '1.0.0'), isTrue);
    expect(isNewerSemver('v1.2.0', '1.1.9+12'), isTrue);
    expect(isNewerSemver('1.0.0', '1.0.0+5'), isFalse);
    expect(isNewerSemver('0.9.9', '1.0.0'), isFalse);
  });
}
