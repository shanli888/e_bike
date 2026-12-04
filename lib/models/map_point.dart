/// 地图导航页用的轻量定位点（不依赖地图库，便于服务层复用）。
class MapPoint {
  const MapPoint(this.lat, this.lon, this.time);

  final double lat;
  final double lon;
  final DateTime time;
}
