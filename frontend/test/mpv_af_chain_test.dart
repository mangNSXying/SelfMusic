import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/services/equalizer/mpv_af_chain.dart';

void main() {
  test('探针尾过滤器追加在均衡器链尾，关闭时恢复原均衡器链', () {
    const eq =
        '@eq0:lavfi-equalizer=frequency=1000:width_type=q:width=1.414:gain=1.00';
    expect(composeMpvAfChain(eqChain: eq, probeEnabled: false), eq);
    expect(
      composeMpvAfChain(eqChain: eq, probeEnabled: true),
      '$eq,lavfi=[ashowinfo]',
    );
    expect(composeMpvAfChain(eqChain: '', probeEnabled: true),
        'lavfi=[ashowinfo]');
    expect(composeMpvAfChain(eqChain: '', probeEnabled: false), '');
  });
}
