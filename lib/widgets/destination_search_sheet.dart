import 'package:flutter/material.dart';
import 'package:flutter_tencent_map/flutter_tencent_map.dart';

import '../services/navigation_history.dart';
import '../services/tencent_cycling_navigation.dart';
import '../theme/dashboard_theme.dart';

class DestinationSearchSheet extends StatefulWidget {
  const DestinationSearchSheet({
    super.key,
    required this.origin,
    required this.navigation,
    this.history = NavigationHistory.instance,
  });

  final LatLng origin;
  final TencentCyclingNavigation navigation;
  final NavigationHistory history;

  @override
  State<DestinationSearchSheet> createState() => _DestinationSearchSheetState();
}

class _DestinationSearchSheetState extends State<DestinationSearchSheet> {
  final _query = TextEditingController();
  List<CyclingDestination> _results = const [];
  List<NavigationHistoryEntry> _destinations = const [];
  List<String> _keywords = const [];
  String? _status;
  bool _loading = false;
  bool _searched = false;

  @override
  void initState() {
    super.initState();
    _query.addListener(_onQueryChanged);
    _refreshHistory();
  }

  @override
  void dispose() {
    _query.removeListener(_onQueryChanged);
    _query.dispose();
    super.dispose();
  }

  void _onQueryChanged() {
    if (!mounted) return;
    // 清空输入后回到历史面板；有输入时刷新 suffix 按钮即可。
    if (_searched && _query.text.trim().isEmpty) {
      setState(() {
        _searched = false;
        _results = const [];
        _status = null;
      });
    } else {
      setState(() {});
    }
  }

  Future<void> _refreshHistory() async {
    final destinations = await widget.history.loadDestinations();
    final keywords = await widget.history.loadKeywords();
    if (!mounted) return;
    setState(() {
      _destinations = destinations;
      _keywords = keywords;
    });
  }

  void _clearQuery() {
    _query.clear();
    FocusScope.of(context).unfocus();
  }

  Future<void> _search() async {
    final keyword = _query.text.trim();
    if (_loading || keyword.isEmpty) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _loading = true;
      _searched = true;
      _status = null;
      _results = const [];
    });
    await widget.history.rememberKeyword(keyword);
    try {
      final results = await widget.navigation.search(keyword, widget.origin);
      if (!mounted) return;
      setState(() {
        _results = results;
        if (results.isEmpty) _status = '附近没有匹配地点，试试其他关键词';
      });
    } on CyclingNavigationException catch (error) {
      if (mounted) setState(() => _status = error.message);
    } catch (_) {
      if (mounted) setState(() => _status = '地点搜索失败，请重试');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _selectDestination(CyclingDestination destination) async {
    await widget.history.rememberDestination(destination);
    if (mounted && Navigator.of(context).canPop()) {
      Navigator.pop(context, destination);
    }
  }

  Future<void> _searchKeyword(String keyword) async {
    _query.text = keyword;
    await _search();
  }

  Widget _sectionTitle(String title, {VoidCallback? onClear}) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 12, 4, 4),
      child: Row(
        children: [
          Text(
            title,
            style: const TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w600,
              color: DashColors.txt,
            ),
          ),
          const Spacer(),
          if (onClear != null)
            TextButton(
              onPressed: onClear,
              child: const Text('清空'),
            ),
        ],
      ),
    );
  }

  Widget _buildHistory() {
    if (_destinations.isEmpty && _keywords.isEmpty) {
      return ListView(
        children: const [
          SizedBox(height: 48),
          Icon(Icons.history, size: 36, color: DashColors.muted),
          SizedBox(height: 12),
          Center(
            child: Text(
              '暂无历史记录',
              style: TextStyle(color: DashColors.txt, fontSize: 15),
            ),
          ),
          SizedBox(height: 6),
          Center(
            child: Text(
              '搜索并选择一个地点后，会显示在这里',
              style: TextStyle(color: DashColors.muted, fontSize: 12),
            ),
          ),
        ],
      );
    }

    return ListView(
      children: [
        if (_destinations.isNotEmpty) ...[
          _sectionTitle(
            '历史导航',
            onClear: () async {
              await widget.history.clearDestinations();
              await _refreshHistory();
            },
          ),
          for (final entry in _destinations)
            ListTile(
              leading: const Icon(Icons.history, color: DashColors.muted),
              title: Text(entry.name),
              subtitle: entry.address.isEmpty ? null : Text(entry.address),
              onTap: () => _selectDestination(entry.destination),
              trailing: IconButton(
                tooltip: '删除 ${entry.name}',
                icon: const Icon(Icons.close, size: 18),
                onPressed: () async {
                  await widget.history.removeDestination(entry);
                  await _refreshHistory();
                },
              ),
            ),
        ],
        if (_keywords.isNotEmpty) ...[
          _sectionTitle(
            '搜索记录',
            onClear: () async {
              await widget.history.clearKeywords();
              await _refreshHistory();
            },
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
            child: Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final keyword in _keywords)
                  ActionChip(
                    avatar: const Icon(Icons.search, size: 16),
                    label: Text(keyword),
                    onPressed: () => _searchKeyword(keyword),
                  ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 12),
      ],
    );
  }

  Widget _buildResults() {
    if (_status case final status?) {
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: Semantics(liveRegion: true, child: Text(status)),
          ),
          if (_results.isNotEmpty)
            Expanded(child: _buildResultList()),
        ],
      );
    }
    return _buildResultList();
  }

  Widget _buildResultList() {
    return ListView.builder(
      itemCount: _results.length,
      itemBuilder: (context, index) {
        final destination = _results[index];
        return ListTile(
          leading: const Icon(Icons.place_outlined),
          title: Text(destination.name),
          subtitle: destination.address.isEmpty
              ? null
              : Text(destination.address),
          onTap: () => _selectDestination(destination),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding:
            EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: FractionallySizedBox(
          heightFactor: 0.85,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: TextField(
                  controller: _query,
                  readOnly: _loading,
                  autofocus: true,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _search(),
                  decoration: InputDecoration(
                    hintText: '搜索附近的目的地',
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_query.text.isNotEmpty)
                          IconButton(
                            tooltip: '清空输入',
                            onPressed: _clearQuery,
                            icon: const Icon(Icons.close),
                          ),
                        IconButton(
                          tooltip: '搜索',
                          onPressed: _loading ? null : _search,
                          icon: const Icon(Icons.arrow_forward),
                        ),
                      ],
                    ),
                    filled: true,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none,
                    ),
                    contentPadding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                ),
              ),
              if (_loading) const LinearProgressIndicator(),
              Expanded(
                child: _searched ? _buildResults() : _buildHistory(),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
