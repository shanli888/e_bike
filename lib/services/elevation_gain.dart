import 'dart:math' as math;

import '../models/ride_record.dart';

/// 纯 GPS 高程的累计爬升 / 下降计算器。
///
/// 为什么不能「相邻点高差绝对值超过 1m 就累加」：
/// 手机 GPS 的 altitude 是 WGS-84 椭球高，静止时也有几米量级跳动。
/// 40 分钟每秒一个点，逐帧累加抖动能堆出几百米假爬升，
/// 即便整条轨迹的最高海拔只有十几米。
///
/// 做法是先把轨迹按水平距离切成小段（默认 25m），用每段内的高度中值
/// 代表该段地势，只有相邻段中值高差超过 [thresholdM] 才计入。这样短周期
/// 抖动在段内自相抵消，持续爬坡才会留下累计值。
///
/// 另外过滤两类脏数据：水平位移 <3m 的停留点、单段突变 >25m 的定位跳点
/// （如高度丢失时返回 0 / -9999）。
///
/// [add] 供实时记录增量使用；[fromPoints] 供落盘与 GPX 导入时重算。
class ElevationGainCalculator {
  ElevationGainCalculator({
    this.windowM = 25.0,
    this.thresholdM = 1.5,
    this.maxJumpM = 25.0,
    this.minHorizontalM = 3.0,
  })  : assert(windowM > 0),
        assert(thresholdM > 0);

  /// 每个高度统计窗口的水平距离（米）。
  final double windowM;

  /// 相邻窗口平均高差的噪声阈值（米）。
  final double thresholdM;

  /// 单窗口最大合理高差（米），超过视为定位跳点。
  final double maxJumpM;

  /// 水平位移门槛（米）：低于该值的定位点不参与高程统计。
  final double minHorizontalM;

  final List<double> _altitudes = <double>[];
  double _distance = 0;
  double? _lastWindowAlt;
  double _ascent = 0;
  double _descent = 0;

  double get ascentM => _ascent;
  double get descentM => _descent;

  /// 用首个点初始化第一个窗口，不计入爬升。
  void seed(double altitude) {
    if (!altitude.isFinite) return;
    _altitudes.add(altitude);
  }

  /// 输入一个定位点，[horizontalM] 为与上一个定位点的水平球面距离。
  void add(double altitude, {required double horizontalM}) {
    if (!altitude.isFinite) return;
    if (horizontalM < minHorizontalM) return;
    _altitudes.add(altitude);
    _distance += horizontalM;
    // 点很稀时（如 GPX 每 30s 一点）单靠距离会让窗口退化成 1 个点，
    // 中值滤波失效；至少攒够 3 点再结算。
    if (_distance >= windowM && _altitudes.length >= 3) _commitWindow();
  }

  /// 新记录段开始时调用：丢弃未结算的窗口与上一窗口基准，但保留累计值。
  void reset() {
    _altitudes.clear();
    _distance = 0;
    _lastWindowAlt = null;
  }

  /// 新骑行开始时调用：连同累计值一起清零。
  void resetAll() {
    reset();
    _ascent = 0;
    _descent = 0;
  }

  /// 结算不足一个完整窗口的尾部（骑行结束时调用）。
  void flush() {
    if (_altitudes.length >= 2) _commitWindow();
  }

  void _commitWindow() {
    // 用中值而非均值：窗口里混入 -9999 之类的哨兵值时不会被带偏。
    final sorted = List<double>.from(_altitudes)..sort();
    final representative = sorted[sorted.length ~/ 2];
    final previous = _lastWindowAlt;
    if (previous != null) {
      final dh = representative - previous;
      // 哨兵值造成的巨幅跳变：既不累计，也不更新基准。
      if (dh.abs() <= maxJumpM) {
        if (dh > thresholdM) {
          _ascent += dh;
        } else if (dh < -thresholdM) {
          _descent += -dh;
        }
        _lastWindowAlt = representative;
      }
    } else {
      _lastWindowAlt = representative;
    }
    _altitudes.clear();
    _distance = 0;
  }

  /// 按轨迹点离线重算。跨记录段（[RidePoint.gapBefore]）不跨越统计。
  static ({double ascentM, double descentM}) fromPoints(
    List<RidePoint> points, {
    double windowM = 25.0,
    double thresholdM = 1.5,
    double maxJumpM = 25.0,
  }) {
    final calculator = ElevationGainCalculator(
      windowM: windowM,
      thresholdM: thresholdM,
      maxJumpM: maxJumpM,
    );
    if (points.isEmpty) {
      return (ascentM: 0, descentM: 0);
    }
    calculator.seed(points.first.alt);
    for (var i = 1; i < points.length; i++) {
      final prev = points[i - 1];
      final cur = points[i];
      if (cur.gapBefore) {
        calculator.reset();
        calculator.seed(cur.alt);
        continue;
      }
      calculator.add(
        cur.alt,
        horizontalM: _horizontalMeters(prev, cur),
      );
    }
    calculator.flush();
    return (ascentM: calculator.ascentM, descentM: calculator.descentM);
  }

  static double _horizontalMeters(RidePoint a, RidePoint b) {
    const radius = 6371000.0;
    final dLat = (b.lat - a.lat) * math.pi / 180;
    final dLon = (b.lon - a.lon) * math.pi / 180;
    final lat1 = a.lat * math.pi / 180;
    final lat2 = b.lat * math.pi / 180;
    final h = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1) * math.cos(lat2) *
            math.sin(dLon / 2) * math.sin(dLon / 2);
    return radius * 2 * math.atan2(math.sqrt(h), math.sqrt(1 - h));
  }
}
