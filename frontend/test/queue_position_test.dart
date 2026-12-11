import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/widgets/queue_position.dart';

void main() {
  test('队列位置文案：1 基、越界钳制、空队列回退', () {
    expect(queuePositionLabel(0, 3), '第 1 / 3 首');
    expect(queuePositionLabel(499, 1000), '第 500 / 1000 首');
    expect(queuePositionLabel(9, 3), '第 3 / 3 首',
        reason: '下标越界时钳在队尾，不显示第 10 / 3 首');
    expect(queuePositionLabel(-1, 3), '第 1 / 3 首');
    expect(queuePositionLabel(0, 0), isNull, reason: '空队列回退「共 0 首」');

    expect(queuePositionShort(0, 3), '1/3');
    expect(queuePositionShort(499, 1000), '500/1000');
    expect(queuePositionShort(9, 3), '3/3');
    expect(queuePositionShort(0, 0), '0');
  });
}
