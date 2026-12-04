import 'dart:math' as math;
import 'dart:ui' show FontFeature, ImageFilter;

import 'package:flutter/material.dart';

import '../models/ride_record.dart';
import '../services/gpx_file_picker.dart';
import '../services/gpx_service.dart';
import '../services/ride_merge_service.dart';
import '../services/ride_repository.dart';
import '../services/ride_track_colors.dart';
import '../theme/dashboard_theme.dart';
import '../widgets/app_dialogs.dart';
import '../widgets/ride_track_map_view.dart';
import '../widgets/speed_elevation_chart.dart';

/// 详情面板静止时占屏比例，地图可见高度即 1 - 该比例。
const detailRestingExtent = 0.53;

/// 骑行历史列表页：生涯统计 + 每次骑行卡片，点击进入详情。
class RideHistoryScreen extends StatefulWidget {
  const RideHistoryScreen({
    super.key,
    required this.repository,
    this.gpxPicker = const GpxPlatformFilePicker(),
    this.enableNavigation = false,
  });

  final RideRepository repository;
  final GpxFilePicker gpxPicker;
  final bool enableNavigation;

  @override
  State<RideHistoryScreen> createState() => _RideHistoryScreenState();
}

class _RideHistoryScreenState extends State<RideHistoryScreen> {
  List<RideSession> _rides = const [];
  ({int count, double distanceKm, double ascentM})? _totals;
  bool _loading = true;
  // 同一时刻只允许一张卡片露出删除按钮，避免误触。
  String? _openRideId;
  // 合并模式：选择多段骑行，按时间顺序生成一条新记录。
  bool _selecting = false;
  final Set<String> _selectedIds = <String>{};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final rides = await widget.repository.listAll();
    final totals = await widget.repository.totals();
    if (!mounted) return;
    setState(() {
      _rides = rides;
      _totals = totals;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: DashColors.bg,
      appBar: AppBar(
        leading: _selecting
            ? IconButton(
                key: const ValueKey('merge-exit'),
                icon: const Icon(Icons.close),
                tooltip: '退出选择',
                onPressed: _exitSelection,
              )
            : null,
        title: Text(_selecting ? '已选择 ${_selectedIds.length} 段' : '骑行记录'),
        actions: _selecting
            ? [
                IconButton(
                  key: const ValueKey('merge-select-all'),
                  icon: const Icon(Icons.select_all),
                  tooltip: '全选 / 取消全选',
                  onPressed: _toggleSelectAll,
                ),
                IconButton(
                  key: const ValueKey('merge-confirm'),
                  icon: const Icon(Icons.merge_type),
                  tooltip: '合并所选骑行',
                  onPressed:
                      _selectedIds.length >= 2 ? _confirmMerge : null,
                ),
              ]
            : [
                IconButton(
                  key: const ValueKey('merge-entry'),
                  icon: const Icon(Icons.merge_type),
                  onPressed: _enterSelection,
                  tooltip: '合并骑行',
                ),
                IconButton(
                  key: const ValueKey('gpx-import-button'),
                  icon: const Icon(Icons.file_upload),
                  onPressed: _importGpx,
                  tooltip: '导入 GPX',
                ),
                IconButton(
                  icon: const Icon(Icons.refresh),
                  onPressed: _load,
                  tooltip: '刷新',
                ),
              ],
      ),
      body: _loading
          ? const Center(
              child: CircularProgressIndicator(color: DashColors.orange))
          : _rides.isEmpty
              ? _empty()
              : RefreshIndicator(
                  onRefresh: _load,
                  color: DashColors.orange,
                  child: ListView(
                    padding: const EdgeInsets.all(16),
                    children: [
                      _summaryStrip(),
                      const SizedBox(height: 12),
                      if (_selecting) ...[
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 10),
                          decoration: BoxDecoration(
                            color: DashColors.card,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: DashColors.line),
                          ),
                          child: const Text(
                            '选择至少 2 段骑行，按时间顺序合并数据与轨迹',
                            style:
                                TextStyle(color: DashColors.muted, fontSize: 12),
                          ),
                        ),
                        const SizedBox(height: 10),
                      ],
                      Text(
                        '全部骑行（${_rides.length}）',
                        style: const TextStyle(
                            color: DashColors.muted,
                            fontSize: 12,
                            letterSpacing: 1),
                      ),
                      const SizedBox(height: 6),
                      ..._rides.map(
                          (r) => _selecting ? _selectionCard(r) : _rideCard(r)),
                    ],
                  ),
                ),
    );
  }

  void _enterSelection() {
    if (!mounted) return;
    setState(() {
      _selecting = true;
      _selectedIds.clear();
      _openRideId = null;
    });
  }

  void _exitSelection() {
    if (!mounted) return;
    setState(() {
      _selecting = false;
      _selectedIds.clear();
    });
  }

  void _toggleSelectAll() {
    if (!mounted) return;
    setState(() {
      if (_selectedIds.length == _rides.length) {
        _selectedIds.clear();
      } else {
        _selectedIds.addAll(_rides.map((r) => r.id));
      }
    });
  }

  void _toggleSelected(String id) {
    if (!mounted) return;
    setState(() {
      if (!_selectedIds.remove(id)) _selectedIds.add(id);
    });
  }

  Widget _selectionCard(RideSession r) {
    final selected = _selectedIds.contains(r.id);
    return InkWell(
      key: ValueKey('merge-select-${r.id}'),
      onTap: () => _toggleSelected(r.id),
      child: _cardContainer(
        r,
        color: selected
            ? DashColors.green.withValues(alpha: 0.12)
            : DashColors.card,
        borderColor: selected ? DashColors.green : DashColors.line,
        child: Row(
          children: [
            IgnorePointer(
              child: Checkbox(
                key: ValueKey('merge-check-${r.id}'),
                value: selected,
                activeColor: DashColors.green,
                onChanged: (_) {},
              ),
            ),
            const SizedBox(width: 2),
            Expanded(child: _cardContent(r)),
          ],
        ),
      ),
    );
  }

  /// 合并前确认：可改名，明确告知原记录会保留。
  Future<void> _confirmMerge() async {
    final selected = _rides.where((r) => _selectedIds.contains(r.id)).toList();
    if (selected.length < 2) return;
    final count = selected.length;
    final controller = TextEditingController(text: '合并骑行（$count 段）');
    var totalKm = 0.0;
    var totalMoving = 0;
    for (final r in selected) {
      totalKm += r.distanceKm;
      totalMoving += r.movingSeconds;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: DashColors.card,
        title: const Text('合并骑行记录',
            style: TextStyle(color: DashColors.txt, fontSize: 17)),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '将 $count 段骑行合并为一条新记录，'
                '轨迹按时间顺序首尾相接。',
                style: const TextStyle(color: DashColors.txt, fontSize: 13),
              ),
              const SizedBox(height: 6),
              Text(
                '合计 ${totalKm.toStringAsFixed(2)} km · '
                '${RideSession.formatDuration(totalMoving)}',
                style: const TextStyle(color: DashColors.muted, fontSize: 12),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('merge-name-field'),
                controller: controller,
                maxLength: 40,
                decoration: const InputDecoration(
                  labelText: '新记录名称',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '原来的 $count 段记录会保留，不会删除。',
                style: const TextStyle(color: DashColors.green, fontSize: 12),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            key: const ValueKey('merge-cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('merge-dialog-confirm'),
            style: FilledButton.styleFrom(backgroundColor: DashColors.green),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('合并'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      // 只新增合并记录，原记录原样保留；失败时也不会影响原数据。
      const service = RideMergeService();
      final merged = service.merge(selected, name: controller.text);
      await widget.repository.save(merged);
      _exitSelection();
      await _load();
      if (mounted) {
        showAppToast(context, '已生成合并记录，原记录已保留');
      }
    } catch (e) {
      if (mounted) showAppToast(context, '合并失败：$e', error: true);
    }
  }

  Widget _empty() {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.route,
              size: 56, color: DashColors.muted.withValues(alpha: 0.5)),
          const SizedBox(height: 16),
          const Text('还没有骑行记录',
              style: TextStyle(color: DashColors.txt, fontSize: 16)),
          const SizedBox(height: 6),
          const Text('回到码表页点击「开始骑行」即可记录',
              style: TextStyle(color: DashColors.muted, fontSize: 12)),
        ],
      ),
    );
  }

  Widget _summaryStrip() {
    final t = _totals!;
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 10),
      decoration: BoxDecoration(
        color: DashColors.card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: DashColors.line),
      ),
      child: Row(
        children: [
          _stat('${t.count}', '次骑行', DashColors.txt),
          _stat(t.distanceKm.toStringAsFixed(1), '总里程 km', DashColors.green),
          _stat(t.ascentM.toStringAsFixed(0), '总爬升 m', DashColors.amber),
        ],
      ),
    );
  }

  Widget _stat(String value, String label, Color color) {
    return Expanded(
      child: Column(
        children: [
          Text(value,
              style: TextStyle(
                  fontFamily: DashFonts.segClassic,
                  fontSize: 20,
                  color: color)),
          const SizedBox(height: 2),
          Text(label,
              style: const TextStyle(color: DashColors.muted, fontSize: 10)),
        ],
      ),
    );
  }

  Widget _rideCard(RideSession r) {
    return _SwipeDeleteCard(
      key: ValueKey('swipe-${r.id}'),
      isOpen: _openRideId == r.id,
      deleteKey: ValueKey('delete-${r.id}'),
      onOpenChanged: (open) {
        if (!mounted) return;
        setState(() => _openRideId = open ? r.id : null);
      },
      onTap: () async {
        final selected = await Navigator.of(context).push<RideSession>(
          MaterialPageRoute(
            builder: (_) => RideDetailScreen(
              ride: r,
              enableNavigation: widget.enableNavigation,
            ),
          ),
        );
        if (mounted && selected != null) {
          Navigator.of(context).pop(selected);
        }
      },
      onDelete: () => _confirmDelete(r),
      child: _cardContainer(r, child: _cardContent(r)),
    );
  }

  Widget _cardContainer(RideSession r,
      {required Widget child, Color? color, Color? borderColor}) {
    return Container(
      key: ValueKey('ride-card-${r.id}'),
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: color ?? DashColors.card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: borderColor ?? DashColors.line),
      ),
      child: child,
    );
  }

  /// 卡片内容（标题行 + 四项指标），普通模式与多选模式共用。
  Widget _cardContent(RideSession r) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Icon(Icons.pedal_bike, color: DashColors.green, size: 16),
            const SizedBox(width: 6),
            Expanded(
              child: Row(
                children: [
                  Flexible(
                    child: Text(r.name,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            color: DashColors.txt,
                            fontSize: 14,
                            fontWeight: FontWeight.w600)),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '${r.startTime.month}/${r.startTime.day} '
                    '${_two(r.startTime.hour)}:${_two(r.startTime.minute)}',
                    style: const TextStyle(
                        color: DashColors.muted, fontSize: 10),
                  ),
                ],
              ),
            ),
            const Icon(Icons.chevron_right,
                color: DashColors.muted, size: 16),
          ],
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            _cell('距离', r.distanceKm.toStringAsFixed(2), 'km'),
            _cell('时长', r.durationLabel, ''),
            _cell('均速', r.avgSpeedKmh.toStringAsFixed(1), ''),
            _cell('爬升', r.ascentM.toStringAsFixed(0), 'm'),
          ],
        ),
      ],
    );
  }

  /// 导入 GPX：先解析预览，用户确认坐标基准后批量入库。
  Future<void> _importGpx() async {
    GpxPickedFile picked;
    try {
      final result = await widget.gpxPicker.pickGpx();
      if (result == null || !mounted) return;
      picked = result;
    } on GpxFileException catch (e) {
      if (mounted) showAppToast(context, e.message, error: true);
      return;
    }

    final service = GpxService();
    final parsed = <GpxCoordinateMode, GpxParseResult>{};
    for (final mode in GpxCoordinateMode.values) {
      try {
        parsed[mode] = service.parse(
          picked.content,
          mode: mode,
          fallbackName: picked.name,
          includeShortTracks: widget.enableNavigation,
        );
      } on FormatException {
        // 一种坐标系解析失败不影响另一种；下面统一校验。
      }
    }
    if (!mounted) return;
    if (parsed.isEmpty) {
      showAppToast(context, '文件不是有效的 GPX 或没有可用轨迹', error: true);
      return;
    }

    var mode = parsed.keys.first;
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setState) {
          final result = parsed[mode]!;
          final eligible =
              result.rides.where((ride) => ride.isWorthRecording).length;
          final skipped = result.skipped + result.rides.length - eligible;
          return AlertDialog(
            backgroundColor: DashColors.card,
            title: const Text('导入 GPX',
                style: TextStyle(color: DashColors.txt, fontSize: 17)),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(picked.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        color: DashColors.txt, fontSize: 14)),
                const SizedBox(height: 10),
                Text(
                  '可导入 $eligible 条骑行'
                  '${skipped > 0 ? '，$skipped 条未达到入库条件' : ''}',
                  style: const TextStyle(
                      color: DashColors.muted, fontSize: 13),
                ),
                if (result.timeSynthesized)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      '文件不含时间（路书导出），已按 '
                      '${GpxService.synthesizedSpeedKmh.toStringAsFixed(0)} km/h 估算时长与均速',
                      style: const TextStyle(
                          color: DashColors.orange, fontSize: 12),
                    ),
                  ),
                const SizedBox(height: 12),
                const Text('文件坐标系',
                    style: TextStyle(color: DashColors.muted, fontSize: 12)),
                const SizedBox(height: 4),
                DropdownButton<GpxCoordinateMode>(
                  key: const ValueKey('gpx-coordinate-mode'),
                  value: mode,
                  dropdownColor: DashColors.card2,
                  isExpanded: true,
                  onChanged: (v) {
                    if (v != null && parsed.containsKey(v)) setState(() => mode = v);
                  },
                  items: const [
                    DropdownMenuItem(
                      value: GpxCoordinateMode.wgs84,
                      child: Text('WGS-84（标准 GPX）',
                          style: TextStyle(color: DashColors.txt, fontSize: 13)),
                    ),
                    DropdownMenuItem(
                      value: GpxCoordinateMode.gcj02,
                      child: Text('GCJ-02（国内地图导出）',
                          style: TextStyle(color: DashColors.txt, fontSize: 13)),
                    ),
                  ],
                ),
              ],
            ),
            actions: [
              TextButton(
                key: const ValueKey('gpx-import-cancel'),
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('取消'),
              ),
              if (widget.enableNavigation && result.rides.isNotEmpty)
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop('navigate'),
                  child: const Text('导航路书'),
                ),
              FilledButton(
                key: const ValueKey('gpx-import-confirm'),
                style: FilledButton.styleFrom(backgroundColor: DashColors.green),
                onPressed: () => Navigator.of(ctx).pop('save'),
                child: const Text('导入'),
              ),
            ],
          );
        },
      ),
    );
    if (action == null || !mounted) return;

    final rides = parsed[mode]!.rides;
    if (action == 'navigate') {
      final selected = rides.length == 1
          ? rides.single
          : await showDialog<RideSession>(
              context: context,
              builder: (ctx) => SimpleDialog(
                title: const Text('选择要导航的轨迹'),
                children: [
                  for (final ride in rides)
                    SimpleDialogOption(
                      onPressed: () => Navigator.of(ctx).pop(ride),
                      child: Text(ride.name),
                    ),
                ],
              ),
            );
      if (mounted && selected != null) Navigator.of(context).pop(selected);
      return;
    }
    final eligible = rides.where((ride) => ride.isWorthRecording).toList();
    if (eligible.isEmpty) {
      showAppToast(context, '没有符合要求的骑行（需 ≥1 km）',
          warning: true);
      return;
    }
    try {
      for (final ride in eligible) {
        await widget.repository.save(ride);
      }
      await _load();
      if (mounted) {
        showAppToast(context, '已导入 ${eligible.length} 条骑行记录');
      }
    } catch (e) {
      if (mounted) showAppToast(context, '导入失败：$e', error: true);
    }
  }

  /// 删除前二次确认，避免误触丢失骑行数据。
  Future<void> _confirmDelete(RideSession ride) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: DashColors.card,
        title: const Text('删除骑行记录',
            style: TextStyle(color: DashColors.txt, fontSize: 17)),
        content: Text(
          '确定删除「${ride.name}」吗？\n删除后无法恢复。',
          style: const TextStyle(color: DashColors.muted, fontSize: 13),
        ),
        actions: [
          TextButton(
            key: const ValueKey('delete-cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('delete-confirm'),
            style: FilledButton.styleFrom(backgroundColor: DashColors.red),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await widget.repository.delete(ride.id);
    _openRideId = null;
    await _load();
  }

  Widget _cell(String label, String value, String unit) {
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: [
          // 数值用 DSEG7、单位用普通字体：数字字体渲染字母会变形。
          // 紧凑排版：单位并入标签行（仍用普通字体），四列只保留
          // 「数值 / 标签+单位」两行，避免为无单位列多留一整行空白。
          SizedBox(
            height: 18,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(value,
                  style: const TextStyle(
                      fontFamily: DashFonts.segClassic,
                      fontSize: 16,
                      height: 1.0,
                      color: DashColors.txt)),
            ),
          ),
          const SizedBox(height: 1),
          SizedBox(
            height: 10,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Text(label,
                    style: const TextStyle(
                        color: DashColors.muted, fontSize: 10, height: 1.0)),
                if (unit.isNotEmpty) ...[
                  const SizedBox(width: 3),
                  Text(unit,
                      style: const TextStyle(
                          color: DashColors.muted, fontSize: 9, height: 1.0)),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  static String _two(int v) => v.toString().padLeft(2, '0');
}

/// 左滑卡片露出删除按钮的列表项。
/// 手指跟随拖动、松手吸附；删除按钮始终需要再点一次才会触发确认弹窗。
class _SwipeDeleteCard extends StatefulWidget {
  const _SwipeDeleteCard({
    super.key,
    required this.isOpen,
    required this.deleteKey,
    required this.onOpenChanged,
    required this.onTap,
    required this.onDelete,
    required this.child,
  });

  final bool isOpen;
  final Key deleteKey;
  final ValueChanged<bool> onOpenChanged;
  final VoidCallback onTap;
  final VoidCallback onDelete;
  final Widget child;

  @override
  State<_SwipeDeleteCard> createState() => _SwipeDeleteCardState();
}

class _SwipeDeleteCardState extends State<_SwipeDeleteCard>
    with SingleTickerProviderStateMixin {
  static const _revealWidth = 80.0;
  static const _flingVelocity = 400.0;

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 180),
    value: widget.isOpen ? 1 : 0,
  );
  double _dragStart = 0;

  @override
  void didUpdateWidget(covariant _SwipeDeleteCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isOpen == oldWidget.isOpen) return;
    // 其他卡片展开时，当前卡片自动收起。
    _controller.animateTo(
      widget.isOpen ? 1 : 0,
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onDragStart(DragStartDetails details) {
    _dragStart = _revealWidth * _controller.value;
  }

  void _onDragUpdate(DragUpdateDetails details) {
    // 左滑 dx 为负，取反后作为展开位移；已展开时向右拖动可收起。
    _controller.value =
        ((_dragStart - details.delta.dx) / _revealWidth).clamp(0.0, 1.0);
  }

  void _onDragEnd(DragEndDetails details) {
    final velocity = details.primaryVelocity ?? 0;
    final open = velocity < -_flingVelocity
        ? true
        : velocity > _flingVelocity
            ? false
            : _controller.value >= 0.5;
    _settle(open);
  }

  void _settle(bool open) {
    _controller.animateTo(
      open ? 1 : 0,
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
    );
    if (widget.isOpen != open) widget.onOpenChanged(open);
  }

  void _onTap() {
    // 展开状态下点卡片先收起，避免误入详情页。
    if (_controller.value > 0.5) {
      _settle(false);
      return;
    }
    widget.onTap();
  }

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(14),
      child: Stack(
        children: [
          // 卡片本身不平移，避免窄屏上把标题截掉；手势只挂在卡片上。
          GestureDetector(
            onHorizontalDragStart: _onDragStart,
            onHorizontalDragUpdate: _onDragUpdate,
            onHorizontalDragEnd: _onDragEnd,
            onTap: _onTap,
            child: SizedBox(width: double.infinity, child: widget.child),
          ),
          // 删除面板初始停在卡片右侧之外（会被 ClipRRect 裁掉），
          // 左滑时滑入卡片右缘。bottom 6 留给卡片自带的列表间距，
          // 避免卡片底部露出一条红色。
          Positioned(
            left: 0,
            top: 0,
            right: 0,
            bottom: 6,
            child: AnimatedBuilder(
              animation: _controller,
              builder: (context, child) => Transform.translate(
                offset: Offset(_revealWidth * (1 - _controller.value), 0),
                child: Align(
                  alignment: Alignment.centerRight,
                  widthFactor: 1,
                  child: child,
                ),
              ),
              child: _deletePanel(),
            ),
          ),
        ],
      ),
    );
  }

  Widget _deletePanel() {
    return SizedBox(
      width: _revealWidth,
      child: ColoredBox(
        color: DashColors.red,
        child: InkWell(
          key: widget.deleteKey,
          onTap: widget.onDelete,
          child: const Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.delete_outline, color: DashColors.bg, size: 22),
              SizedBox(height: 2),
              Text('删除',
                  style: TextStyle(color: DashColors.bg, fontSize: 12)),
            ],
          ),
        ),
      ),
    );
  }
}

/// 骑行详情页：汇总指标、曲线和轨迹地图。
class RideDetailScreen extends StatefulWidget {
  const RideDetailScreen({
    super.key,
    required this.ride,
    this.mapBuilder,
    this.gpxPicker = const GpxPlatformFilePicker(),
    this.enableNavigation = false,
  });

  final RideSession ride;

  /// 轨迹地图构建器，测试时注入假实现避免创建 PlatformView。
  final RideTrackMapBuilder? mapBuilder;
  final GpxFilePicker gpxPicker;
  final bool enableNavigation;

  @override
  State<RideDetailScreen> createState() => _RideDetailScreenState();
}

class _RideDetailScreenState extends State<RideDetailScreen> {
  /// true = 腾讯原生地图，false = 本地网格轨迹（不联网）。
  bool _showOnlineMap = true;

  Future<void> _exportGpx() async {
    final ride = widget.ride;
    final name = ride.name.trim().isEmpty ? '骑行' : ride.name;
    final date = ride.startTime;
    String two(int v) => v.toString().padLeft(2, '0');
    final suggested = '${name}_${date.year}${two(date.month)}${two(date.day)}'
        '_${two(date.hour)}${two(date.minute)}.gpx';
    try {
      final saved = await widget.gpxPicker.saveGpx(
        suggested,
        GpxService().export(ride),
      );
      if (!mounted) return;
      if (saved) {
        showAppToast(context, 'GPX 已导出：$suggested');
      }
    } on GpxFileException catch (e) {
      if (mounted) showAppToast(context, e.message, error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ride = widget.ride;
    final topInset = MediaQuery.paddingOf(context).top;
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    return Scaffold(
      backgroundColor: DashColors.bg,
      body: LayoutBuilder(
        builder: (context, constraints) {
          final size = constraints.biggest;
          return Stack(
            fit: StackFit.expand,
            children: [
              _trackMap(ride, topInset, size),
              _rideSheet(ride, size, topInset, bottomInset),
              Positioned(
                top: topInset + 8,
                left: 16,
                child: Row(
                  children: [
                    IconButton.filled(
                      style: IconButton.styleFrom(
                        backgroundColor: DashColors.card.withValues(alpha: 0.55),
                        foregroundColor: DashColors.txt,
                      ),
                      icon: const BackButtonIcon(),
                      tooltip: MaterialLocalizations.of(context)
                          .backButtonTooltip,
                      onPressed: () => Navigator.maybePop(context),
                    ),
                    const SizedBox(width: 8),
                    IconButton.filled(
                      key: const ValueKey('gpx-export-button'),
                      style: IconButton.styleFrom(
                        backgroundColor: DashColors.card.withValues(alpha: 0.55),
                        foregroundColor: DashColors.txt,
                      ),
                      icon: const Icon(Icons.file_download, size: 20),
                      tooltip: '导出 GPX',
                      onPressed: _exportGpx,
                    ),
                    if (widget.enableNavigation && ride.points.length >= 2) ...[
                      const SizedBox(width: 8),
                      IconButton.filled(
                        key: const ValueKey('navigate-track-button'),
                        style: IconButton.styleFrom(
                          backgroundColor: DashColors.card.withValues(alpha: 0.55),
                          foregroundColor: DashColors.txt,
                        ),
                        icon: const Icon(Icons.navigation_outlined, size: 20),
                        tooltip: '沿轨迹导航',
                        onPressed: () => Navigator.of(context).pop(ride),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _rideSheet(
    RideSession ride,
    Size size,
    double topInset,
    double bottomInset,
  ) {
    const restingExtent = detailRestingExtent;
    const handleHeight = 26.0;
    const corners = BorderRadius.vertical(top: Radius.circular(30));
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final highContrast = MediaQuery.highContrastOf(context);

    return DraggableScrollableSheet(
      initialChildSize: restingExtent,
      minChildSize: restingExtent,
      maxChildSize:
          (1 - (topInset + 64) / size.height).clamp(restingExtent, 1.0),
      snap: !reduceMotion,
      snapAnimationDuration: const Duration(milliseconds: 260),
      shouldCloseOnMinExtent: false,
      builder: (context, scrollController) => Align(
        alignment: Alignment.bottomCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: DecoratedBox(
            key: const ValueKey('ride-detail-sheet'),
            decoration: const BoxDecoration(
              borderRadius: corners,
              boxShadow: [
                BoxShadow(
                  color: Color(0x50000918),
                  blurRadius: 26,
                  offset: Offset(0, -5),
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: corners,
              child: Stack(
                children: [
                  if (!highContrast)
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      height: 80,
                      child: ClipRect(
                        child: BackdropFilter(
                          filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                          child: const SizedBox.expand(),
                        ),
                      ),
                    ),
                  if (highContrast)
                    const Positioned.fill(
                        child: ColoredBox(color: DashColors.bg))
                  else ...[
                    const Positioned.fill(
                      top: 80,
                      child: ColoredBox(color: DashColors.bg),
                    ),
                    const Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      height: 80,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [Color(0xD9101729), DashColors.bg],
                          ),
                        ),
                      ),
                    ),
                  ],
                  ListView(
                    key: const ValueKey('ride-detail-scroll'),
                    controller: scrollController,
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: EdgeInsets.fromLTRB(
                      24,
                      handleHeight + 10,
                      24,
                      bottomInset + 28,
                    ),
                    children: [
                      _rideSummary(ride),
                      const SizedBox(height: 22),
                      const Text(
                        '骑行数据',
                        style: TextStyle(
                          color: DashColors.txt,
                          fontSize: 19,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 6),
                      _metricsGrid(ride),
                      const SizedBox(height: 20),
                      SpeedElevationChart(
                        points: ride.points,
                        maxSpeedKmh: ride.maxSpeedKmh,
                      ),
                    ],
                  ),
                  const Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    height: handleHeight,
                    child: IgnorePointer(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [Color(0xEB131A2B), Color(0x00131A2B)],
                          ),
                        ),
                        child: Center(
                          child: SizedBox(
                            width: 36,
                            height: 4,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: Color(0xFF9AA6BC),
                                borderRadius:
                                    BorderRadius.all(Radius.circular(2)),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _rideSummary(RideSession ride) {
    final date = ride.startTime;
    final hour = date.hour.toString().padLeft(2, '0');
    final minute = date.minute.toString().padLeft(2, '0');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          ride.name.trim().isEmpty ? '骑行' : ride.name,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: DashColors.txt,
            fontSize: 25,
            height: 1.18,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 5),
        Text(
          '${date.year}年${date.month}月${date.day}日 · $hour:$minute',
          style: const TextStyle(color: DashColors.muted2, fontSize: 13),
        ),
      ],
    );
  }

  Widget _trackMap(RideSession ride, double topInset, Size size) {
    final hasTrack = ride.points.length >= 2;
    // 详情面板静止时占屏 0.53，地图实际露出的高度就是剩下的部分。
    final mapHeight = size.height * (1 - detailRestingExtent);
    return Stack(
      key: const ValueKey('ride-track-map'),
      fit: StackFit.expand,
      children: [
        const ColoredBox(color: Color(0xFF0E1626)),
        if (!hasTrack)
          const Align(
            alignment: Alignment(0, -0.5),
            child: Text('本次无轨迹点',
                style: TextStyle(color: DashColors.muted)),
          )
        else if (_showOnlineMap)
          // 原生地图只铺满可见区域：被详情面板盖住的下半屏不渲染，
          // 相机也按这块区域取景，轨迹不会被面板压住。
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: mapHeight,
            child: RideTrackMapView(
              points: ride.points,
              mapBuilder: widget.mapBuilder,
            ),
          )
        else
          Positioned.fill(child: _gridMap(ride.points, topInset)),
        if (hasTrack)
          Positioned(
            top: topInset + 8,
            right: 12,
            child: _mapLayerToggle(
              showingMap: _showOnlineMap,
              onPressed: () =>
                  setState(() => _showOnlineMap = !_showOnlineMap),
            ),
          ),
      ],
    );
  }

  /// 本地自绘网格轨迹：不联网、不需要 Key，作为地图不可用时的回退视图。
  Widget _gridMap(List<RidePoint> points, double topInset) {
    return Stack(
      children: [
        Positioned.fill(
          child: CustomPaint(
            key: const ValueKey('ride-track-grid'),
            painter: _TrackPainter(points, topInset),
          ),
        ),
        Positioned(
          top: topInset + 64,
          right: 20,
          child: const Text('N ↑',
              style: TextStyle(color: DashColors.muted, fontSize: 11)),
        ),
      ],
    );
  }

  /// 右上角图层按钮：一键在腾讯原生地图与本地网格之间切换。
  /// 只保留图标，避免文字在窄屏上压占地图；语义通过 Tooltip 暴露。
  Widget _mapLayerToggle({
    required bool showingMap,
    required VoidCallback onPressed,
  }) {
    return Tooltip(
      message: showingMap ? '切换到简化网格轨迹' : '显示腾讯地图底图',
      child: Material(
        color: Colors.white,
        elevation: 2,
        shadowColor: const Color(0x33000000),
        borderRadius: BorderRadius.circular(9),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey('map-layer-toggle'),
          borderRadius: BorderRadius.circular(9),
          onTap: onPressed,
          child: SizedBox(
            width: 40,
            height: 40,
            child: Icon(
              // 实心=正在显示地图详情，空心=当前是简化网格。
              // 不用 layers_clear：小尺寸下的斜杠容易被误读成静音。
              showingMap ? Icons.layers : Icons.layers_outlined,
              size: 22,
              color: const Color(0xFF263746),
            ),
          ),
        ),
      ),
    );
  }

  Widget _metricsGrid(RideSession ride) {
    final cells = <(String, String, String)>[
      ('距离', ride.distanceKm.toStringAsFixed(2), 'km'),
      ('移动时长', ride.durationLabel, ''),
      ('均速', ride.avgSpeedKmh.toStringAsFixed(1), 'km/h'),
      ('极速', ride.maxSpeedKmh.toStringAsFixed(1), 'km/h'),
      ('爬升', ride.ascentM.toStringAsFixed(0), 'm'),
      ('下降', ride.descentM.toStringAsFixed(0), 'm'),
      ('最高海拔', RideChartData.maxAltitude(ride.points).toStringAsFixed(0), 'm'),
      ('消耗', '${ride.calories}', 'kcal'),
    ];
    return Table(
      key: const ValueKey('ride-metrics-grid'),
      border: const TableBorder(
        horizontalInside: BorderSide(color: DashColors.subDivider),
      ),
      children: [
        for (var i = 0; i < cells.length; i += 2)
          TableRow(
            children: [
              for (var index = i; index < i + 2; index++)
                Padding(
                  key: ValueKey('ride-metric-$index'),
                  padding: EdgeInsets.fromLTRB(
                    index.isEven ? 0 : 8,
                    8,
                    index.isEven ? 8 : 0,
                    9,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        cells[index].$1,
                        style: const TextStyle(
                          color: DashColors.muted2,
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text.rich(
                        TextSpan(
                          text: cells[index].$2,
                          children: [
                            if (cells[index].$3.isNotEmpty)
                              TextSpan(
                                text: ' ${cells[index].$3}',
                                style: const TextStyle(
                                  color: DashColors.muted2,
                                  fontSize: 12,
                                  letterSpacing: 0,
                                ),
                              ),
                          ],
                        ),
                        style: TextStyle(
                          color: index == 0 ? DashColors.green : DashColors.txt,
                          fontSize: index < 2 ? 29 : 23,
                          height: 1.12,
                          letterSpacing: -0.5,
                          fontWeight: FontWeight.w600,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
      ],
    );
  }
}

/// 等距投影轨迹绘制：把经纬度线性映射到画布局部坐标，不依赖任何地图底图/SDK。
/// 底图是自绘的经纬网格（仅作空间参考，不含任何真实地理要素/边界/地名）。
class _TrackPainter extends CustomPainter {
  _TrackPainter(this.points, this.topInset);

  final List<RidePoint> points;
  final double topInset;

  @override
  void paint(Canvas canvas, Size size) {
    var minLat = points.first.lat;
    var maxLat = minLat;
    var minLon = points.first.lon;
    var maxLon = minLon;
    for (final p in points) {
      if (p.lat < minLat) minLat = p.lat;
      if (p.lat > maxLat) maxLat = p.lat;
      if (p.lon < minLon) minLon = p.lon;
      if (p.lon > maxLon) maxLon = p.lon;
    }
    // 纬度随纬度的经度缩放，避免高纬度拉伸
    final cosLat = math.cos((minLat + maxLat) / 2 * math.pi / 180);
    final spanX = ((maxLon - minLon) * cosLat).abs();
    final spanY = (maxLat - minLat).abs();
    var span = spanX > spanY ? spanX : spanY;
    // 两点重合时给一个默认视野，仍能画出网格底图，不至于整块空白。
    if (span < 1e-9) {
      span = 0.01;
      minLon -= 0.005;
      maxLon += 0.005;
      minLat -= 0.005;
      maxLat += 0.005;
    }
    const pad = 26.0;
    final drawW = size.width - pad * 2;
    // 地图实际可见高度（详情面板挡住下半屏），轨迹只画在这块区域内。
    final routeBottom = size.height * (1 - detailRestingExtent);
    // 顶部给按钮让出空间，底部不贴着面板。
    final routeTop = math.min(topInset + 52, routeBottom * 0.2);
    final drawH = routeBottom - routeTop - 12;
    // 留一点余量：轨迹不贴边，发光描边不会被裁，视觉上也更居中。
    const fitRatio = 0.82;
    final scale = (drawW < drawH ? drawW / span : drawH / span) * fitRatio;
    final offX = (size.width - spanX * scale) / 2;
    // 轨迹中心对齐可见地图区中心，略下移给顶部按钮让位。
    final centerY = routeBottom / 2 + 10;
    final offY = centerY - spanY * scale / 2;

    // 先画简略网格底图（视野覆盖整块画布，随轨迹范围自适应步长）。
    _drawGrid(canvas, size, minLat, maxLat, minLon, cosLat, scale, offX, offY);

    Offset toOffset(RidePoint p) => Offset(
          offX + (p.lon - minLon) * cosLat * scale,
          offY + (maxLat - p.lat) * scale,
        );

    final offsets = [for (final p in points) toOffset(p)];
    final buckets = RideTrackColors.buckets(points);
    // 与腾讯地图使用同一套相对速度分色。逐段绘制并用圆头端点，
    // 相邻段之间不会出现缝隙；外发光同样跟随该段颜色。
    for (var i = 0; i < offsets.length - 1; i++) {
      // 合并记录里的段间断点：两段各自成线，不画跨越空白的假轨迹。
      if (points[i + 1].gapBefore) continue;
      final color = RideTrackColors.colorFor(buckets[i]);
      canvas.drawLine(
        offsets[i],
        offsets[i + 1],
        Paint()
          ..strokeWidth = 5
          ..strokeCap = StrokeCap.round
          ..color = color.withValues(alpha: 0.16),
      );
      canvas.drawLine(
        offsets[i],
        offsets[i + 1],
        Paint()
          ..strokeWidth = 2.6
          ..strokeCap = StrokeCap.round
          ..color = color,
      );
    }

    // 每段的起终点：合并记录会出现多个起点/终点。
    final startPaint = Paint()..color = DashColors.green;
    final endPaint = Paint()..color = const Color(0xFFFF4D5E);
    canvas.drawCircle(offsets.first, 5, startPaint);
    for (var i = 0; i < points.length; i++) {
      if (points[i].gapBefore) canvas.drawCircle(offsets[i], 5, startPaint);
      if (i > 0 && points[i].gapBefore) {
        canvas.drawCircle(offsets[i - 1], 5, endPaint);
      }
    }
    canvas.drawCircle(offsets.last, 5, endPaint);

    _drawScaleBar(canvas, size, scale, routeBottom);
  }

  /// 按当前缩放画比例尺：长度正好等于一格网格对应的地面距离，
  /// 画在可见地图区域右下角，不遮挡左侧轨迹。
  void _drawScaleBar(
      Canvas canvas, Size size, double scale, double routeBottom) {
    if (scale <= 0 || !scale.isFinite) return;
    // 等距投影下横纵同尺度：1 像素 ≈ 110540/scale 米（按纬度方向）。
    final metersPerPixel = 110540 / scale;
    final meters = _gridStepMeters(scale, size.width);
    if (meters <= 0 || !meters.isFinite) return;
    final barPx = meters / metersPerPixel;
    if (barPx <= 0 || barPx > size.width - 40) return;

    final x = size.width - 20 - barPx;
    final y = routeBottom - 18;
    final paint = Paint()
      ..color = DashColors.muted
      ..strokeWidth = 1.4;
    canvas
      ..drawLine(Offset(x, y), Offset(x + barPx, y), paint)
      ..drawLine(Offset(x, y - 4), Offset(x, y + 4), paint)
      ..drawLine(Offset(x + barPx, y - 4), Offset(x + barPx, y + 4), paint);

    final label = meters >= 1000
        ? '${(meters / 1000).toStringAsFixed(meters % 1000 == 0 ? 0 : 1)} km'
        : '${meters.round()} m';
    final text = TextPainter(
      text: TextSpan(
        text: label,
        style: const TextStyle(color: DashColors.muted, fontSize: 10),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    text.paint(canvas, Offset(x + (barPx - text.width) / 2, y - 15));
  }

  /// 网格一格的地面距离（米）：取画布宽度约 1/6 对应的实际距离，
  /// 再规整到 1/2/5×10^n。横纵共用该值，保证每格代表相同距离。
  double _gridStepMeters(double scale, double width) {
    if (scale <= 0 || !scale.isFinite) return 0;
    return _niceStep((width / 6) * 110540 / scale);
  }

  /// 自绘经纬度参考网格：横纵按同一地面步长绘制（近似正方形），
  /// 不绘制任何真实地理要素。
  void _drawGrid(Canvas canvas, Size size, double minLat, double maxLat,
      double minLon, double cosLat, double scale, double offX, double offY) {
    if (cosLat <= 0) return;
    final stepMeters = _gridStepMeters(scale, size.width);
    if (stepMeters <= 0 || !stepMeters.isFinite) return;
    final lonStep = stepMeters / (cosLat * 111320);
    final latStep = stepMeters / 110540;

    // 画布可见范围对应的经纬度（把 offX/offY 的平移反推回地理坐标）。
    final viewMinLon = minLon - offX / (cosLat * scale);
    final viewMaxLon = minLon + (size.width - offX) / (cosLat * scale);
    final viewMaxLat = maxLat + offY / scale;
    final viewMinLat = maxLat - (size.height - offY) / scale;

    final minor = Paint()
      ..color = DashColors.line.withValues(alpha: 0.6)
      ..strokeWidth = 0.8;
    final major = Paint()
      ..color = DashColors.line.withValues(alpha: 0.95)
      ..strokeWidth = 1.4;

    // 竖线（经线）：lon 递增，x 随之右移。
    var i = 0;
    for (var lon = (viewMinLon / lonStep).floor() * lonStep;
        lon <= viewMaxLon + 1e-12;
        lon += lonStep, i++) {
      final x = offX + (lon - minLon) * cosLat * scale;
      canvas.drawLine(
          Offset(x, 0), Offset(x, size.height), i % 5 == 0 ? major : minor);
    }
    // 横线（纬线）：lat 递增，y 随之上移。
    i = 0;
    for (var lat = (viewMinLat / latStep).floor() * latStep;
        lat <= viewMaxLat + 1e-12;
        lat += latStep, i++) {
      final y = offY + (maxLat - lat) * scale;
      canvas.drawLine(
          Offset(0, y), Offset(size.width, y), i % 5 == 0 ? major : minor);
    }
  }

  /// 取接近 raw 的整齐步长（1/2/5 × 10^n）。
  static double _niceStep(double raw) {
    if (raw <= 0 || !raw.isFinite) return 0;
    final power = math.log(raw) / math.ln10;
    final base = math.pow(10, power.floor()).toDouble();
    final f = raw / base;
    final m = f <= 1
        ? 1.0
        : f <= 2
            ? 2.0
            : f <= 5
                ? 5.0
                : 10.0;
    return m * base;
  }

  @override
  bool shouldRepaint(covariant _TrackPainter old) =>
      old.points != points || old.topInset != topInset;
}
