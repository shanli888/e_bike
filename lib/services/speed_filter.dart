/// GPS 速度的静止判定与轻量平滑。
///
/// 手机静止时定位速度并不是 0：卫星解算的残余误差会让它稳定抖出
/// 1~3 km/h，偶尔还能蹦到 5 km/h 以上。直接显示就会出现「车没动、
/// 速度在飘」。这里用三道闸把静止段压成真正的 0：
///
///  1. **死区**：低于 [stillThresholdKmh] 一律当 0；
///  2. **起跳确认**：从静止转为运动要连续 [startSamples] 个样本越过死区，
///     单点噪声（一个 5 km/h 的毛刺）不会让速度跳出来；
///  3. **平滑**：已经在动之后做一次轻度 EMA，指针不至于跟着噪声抖。
///
/// 停下来的方向是「立刻」的：任何一个样本落回死区就归零，不需要确认，
/// 这样松开车把的瞬间读数就掉到 0，符合码表的手感。
class SpeedFilter {
  SpeedFilter({
    this.stillThresholdKmh = 3.0,
    this.startSamples = 2,
    this.smoothing = 0.55,
  });

  /// 死区门限（km/h）：低于它一律显示 0。
  final double stillThresholdKmh;

  /// 从静止转为运动需要的连续样本数。
  final int startSamples;

  /// 运动中的 EMA 平滑系数（0~1，越大越跟手）。
  final double smoothing;

  /// 超过这个值直接当异常值丢掉（下坡都骑不到 120 km/h）。
  static const double maxPlausibleKmh = 120;

  double _value = 0;
  int _aboveThreshold = 0;

  /// 当前平滑后的速度（km/h），静止时恒为 0。
  double get value => _value;

  /// 是否已经确认在移动（里程累加等逻辑可以据此判断）。
  bool get isMoving => _value > 0;

  /// 喂入一个原始速度（km/h），返回应当显示的速度。
  double update(double rawKmh) {
    // 异常值（NaN、负值、离谱大值）当静止处理，别让它污染平滑值。
    if (!rawKmh.isFinite || rawKmh < 0 || rawKmh > maxPlausibleKmh) {
      return _stop();
    }
    if (rawKmh < stillThresholdKmh) return _stop();

    _aboveThreshold++;
    // 刚越过死区：先按住 0，等下一个样本确认，挡掉单点毛刺。
    if (_aboveThreshold < startSamples) {
      _value = 0;
      return _value;
    }
    // 起步时直接跟上真实速度，不做爬坡，否则起步读数会肉好几秒。
    if (_value == 0) {
      _value = rawKmh;
      return _value;
    }
    _value += (rawKmh - _value) * smoothing;
    return _value;
  }

  /// 归零（停掉定位、切换速度来源时调用）。
  void reset() {
    _value = 0;
    _aboveThreshold = 0;
  }

  double _stop() {
    _aboveThreshold = 0;
    _value = 0;
    return _value;
  }
}
