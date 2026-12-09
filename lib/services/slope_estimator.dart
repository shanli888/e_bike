/// 基于距离窗口的实时坡度估算器（纯 Dart，便于单测）。
///
/// 为什么不用相邻两点直接相减：
/// 手机 GPS 高程有几米噪声，而定位点最短只隔 3 m，单点差分会把噪声放大成
/// 几十甚至上百百分比的假坡度，再被钳位成 ±100% 显示出来。
///
/// 做法是累计 [windowM] 水平距离后，用窗口内高度中值代表这段地势，与上一窗口
/// 中值相除得到坡度。中值能挡住单个高程跳点；超过 [maxGradePercent] 的结果
/// 视为无效数据并保留上一有效值，而不是伪装成 ±100% 的陡坡。
///
/// [minSpeedKmh] 以下（等红灯、推车）不更新，避免原地晃动时高度噪声被放大。
class SlopeEstimator {
  SlopeEstimator({
    this.windowM = 25.0,
    this.maxGradePercent = 45.0,
    this.minSamples = 3,
    this.maxSampleM = 100.0,
    this.minSpeedKmh = 3.0,
    this.smoothing = 0.3,
  })  : assert(windowM > 0),
        assert(maxGradePercent > 0),
        assert(minSamples >= 2),
        assert(smoothing >= 0 && smoothing <= 1);

  /// 一个高度统计窗口覆盖的水平距离（米）。
  final double windowM;

  /// 合理坡度上限（百分比）。超过视为定位噪声，不更新显示值。
  final double maxGradePercent;

  /// 窗口内最少采样点数，稀疏采样时保证中值有意义。
  final int minSamples;

  /// 单点水平位移超过该值视为跳点，丢弃并重置窗口。
  final double maxSampleM;

  /// 低于该速度不更新坡度（km/h）。
  final double minSpeedKmh;

  /// 新窗口坡度对显示值的权重，其余权重给上一显示值。
  final double smoothing;

  final List<double> _altitudes = <double>[];
  double _distance = 0;
  double? _baselineAlt;
  double? _smoothed;

  /// 当前坡度（百分比），null 表示还没有有效结果。
  double? get value => _smoothed;

  /// 输入一个定位点，返回更新后的坡度。
  double? add({
    required double altitude,
    required double horizontalM,
    double? speedKmh,
  }) {
    if (!altitude.isFinite) return _smoothed;
    if (speedKmh != null && speedKmh < minSpeedKmh) {
      _resetWindow();
      return _smoothed;
    }
    // 原地不动的点不参与窗口，但也不必丢弃已有基准。
    if (horizontalM <= 0) return _smoothed;
    if (horizontalM > maxSampleM) {
      _resetWindow();
      return _smoothed;
    }

    _baselineAlt ??= altitude;
    _altitudes.add(altitude);
    _distance += horizontalM;
    if (_distance < windowM || _altitudes.length < minSamples) {
      return _smoothed;
    }

    final sorted = List<double>.from(_altitudes)..sort();
    final representative = sorted[sorted.length ~/ 2];
    final grade = (representative - _baselineAlt!) / _distance * 100;
    _resetWindow(keepBaseline: true);
    _baselineAlt = representative;

    if (!grade.isFinite || grade.abs() > maxGradePercent) {
      // 定位跳变导致的荒谬坡度：不显示、也不参与平滑。
      return _smoothed;
    }
    _smoothed = _smoothed == null
        ? grade
        : _smoothed! * (1 - smoothing) + grade * smoothing;
    return _smoothed;
  }

  /// 新骑行开始时清空窗口与显示值。
  void reset() {
    _resetWindow();
    _smoothed = null;
  }

  void _resetWindow({bool keepBaseline = false}) {
    _altitudes.clear();
    _distance = 0;
    if (!keepBaseline) _baselineAlt = null;
  }
}
