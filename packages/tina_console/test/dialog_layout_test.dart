import 'package:test/test.dart';
import 'package:tina_console/tina_console.dart';

void main() {
  test('back stays visible and the current level survives narrow widths', () {
    for (var width = 3; width <= 90; width++) {
      final hints = navigationHints(width,
          action: 'Enter open', extra: ['←→ category', 'Tab scope', '? help']);
      expect(visibleWidth(hints), lessThanOrEqualTo(width));
      expect(hints, endsWith(width < 8 ? 'Esc' : 'Esc back'));
      final trail = navigationTrail(['Settings', 'Plugins', '日本語'], width);
      expect(visibleWidth(trail), lessThanOrEqualTo(width));
      if (width >= 6) expect(trail, endsWith('日本語'));
    }
  });

  test(
      'preferred dialog dimensions are centered and constrained by the viewport',
      () {
    for (final (width, height) in [(160, 40), (40, 8), (1, 1), (0, 0)]) {
      final layout = ScreenLayout.fromSize(width, height, split: false);
      final area = dialogArea(layout);
      final bounds =
          dialogBounds(layout, preferredWidth: 88, preferredHeight: 24);
      expect(bounds.width, 88.clamp(0, area.width));
      expect(bounds.height, 24.clamp(0, area.height));
      expect(bounds.row, area.row + (area.height - bounds.height) ~/ 2);
      expect(bounds.col, area.col + (area.width - bounds.width) ~/ 2);
      expect(bounds.right, lessThanOrEqualTo(area.right));
      expect(bounds.bottom, lessThanOrEqualTo(area.bottom));
    }
  });
}
