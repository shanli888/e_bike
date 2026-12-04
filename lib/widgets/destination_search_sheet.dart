import 'package:flutter/material.dart';
import 'package:flutter_tencent_map/flutter_tencent_map.dart';

import '../services/tencent_cycling_navigation.dart';

class DestinationSearchSheet extends StatefulWidget {
  const DestinationSearchSheet({
    super.key,
    required this.origin,
    required this.navigation,
  });

  final LatLng origin;
  final TencentCyclingNavigation navigation;

  @override
  State<DestinationSearchSheet> createState() => _DestinationSearchSheetState();
}

class _DestinationSearchSheetState extends State<DestinationSearchSheet> {
  final _query = TextEditingController();
  List<CyclingDestination> _results = const [];
  String? _status;
  bool _loading = false;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final keyword = _query.text.trim();
    if (_loading || keyword.isEmpty) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _loading = true;
      _status = null;
      _results = const [];
    });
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
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: TextField(
                  controller: _query,
                  readOnly: _loading,
                  autofocus: true,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _search(),
                  decoration: InputDecoration(
                    labelText: '搜索附近的目的地',
                    hintText: '输入地点名称或地址',
                    suffixIcon: IconButton(
                      tooltip: '搜索',
                      onPressed: _loading ? null : _search,
                      icon: const Icon(Icons.search),
                    ),
                  ),
                ),
              ),
              if (_loading) const LinearProgressIndicator(),
              if (_status case final status?)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Semantics(liveRegion: true, child: Text(status)),
                ),
              Expanded(
                child: ListView.builder(
                  itemCount: _results.length,
                  itemBuilder: (context, index) {
                    final destination = _results[index];
                    return ListTile(
                      leading: const Icon(Icons.place_outlined),
                      title: Text(destination.name),
                      subtitle: destination.address.isEmpty
                          ? null
                          : Text(destination.address),
                      onTap: () => Navigator.pop(context, destination),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
