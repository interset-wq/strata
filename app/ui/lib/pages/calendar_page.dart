import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../app/theme.dart';
import '../core/providers.dart';
import '../data/api/strata_api.dart';
import '../widgets/back_to_top.dart';
import '../widgets/book_row_tile.dart';

/// 发书日历（docs/14 P1，底部导航替换搜索 tab）：
/// 「同期出发的作品」——按 est_date 聚合 seed 书浏览。粒度段为月/周/VIP，
/// 日视图只经点格子下钻进入：
///  - 月视图（默认）：7 列日期格（每格作品数），点有书格子进日视图
///  - 周视图：7 行（每日一行）+ 前三本迷你卡，点行进日视图
///  - 日视图：全量列表（收藏降序，带 est_conf 精度徽标），点「月」回网格
/// 口径（docs/14 §1.3）：日期是「作品创建时间估计」，非首章发布日期，
/// UI 标「入库日期（估计）」；low 档只入月视图（引擎侧过滤）；
/// 首次落点 = /calendar 的 bounds.last（两层并集），回退 manifest
/// genMin..genMax；前后翻页不设上限，年月选择器 2000–2100。
/// 所有全平台数字必须带「估计/~」标注；
/// 估计只覆盖完整数据月——App 层由 bounds 末日是否在月末判定，不完整月
/// （当前 2026-10）整月不展示全平台数字，种子与引擎不改。
/// 推荐层不消费日历——只改变浏览路径，不改打分（12 §信号白名单）。
class CalendarPage extends ConsumerStatefulWidget {
  const CalendarPage({super.key});

  @override
  ConsumerState<CalendarPage> createState() => _CalendarPageState();
}

class _CalendarPageState extends ConsumerState<CalendarPage>
    with SingleTickerProviderStateMixin {
  static const _weekdays = ['一', '二', '三', '四', '五', '六', '日'];

  static const _pickerMinYear = 2000;
  static const _pickerMaxYear = 2100;

  String _granularity = 'month'; // month|week|day
  String _vipTab = 'preorder'; // preorder|vippush（VIP 期次下的一条数据线）
  late final TabController _vipTabController = TabController(
    length: 2,
    vsync: this,
    initialIndex: 0,
  );
  late DateTime _focus = DateTime(2025, 1, 1); // 用户当前聚焦日（统一锚点）

  // 日历 bounds（聚合层返回的日期范围）只用于首次落点和估计口径，
  // 不再限制前后翻页；VIP 是在线期次，本来就不该被 seed 右删失卡住。
  DateTime? _boundFirst, _boundLast;
  bool _userMoved = false; // 手动翻页后不再自动落点

  final _dayScroll = ScrollController();
  bool _showTop = false;

  // 高误差尾部不估算（2026-11-26 用户裁定「高误差区直接不估算总数」）：
  // bounds 末日停在月中的月份数据不完整（当前 2026-10 只到 07 日，月总量与
  // 实际可差一个数量级），该月及之后不显示任何全平台数字。估计上界 = 上一个
  // 完整月的月末；末日恰在月末则该月完整、照常估计。判定只用 /calendar 的
  // bounds，不改种子（docs/14 §1.3）。
  DateTime? get _estimateThrough {
    final last = _boundLast;
    if (last == null) return null;
    final monthEnd = DateTime(last.year, last.month + 1, 0);
    return last.isBefore(monthEnd)
        ? DateTime(last.year, last.month, 0)
        : monthEnd;
  }

  // 当前视图完全落在估计覆盖之后 → 不展示任何全平台数字。
  bool get _noEstimate =>
      _estimateThrough != null && _viewStart().isAfter(_estimateThrough!);

  bool _suppressUniverse(String date) {
    final cut = _estimateThrough;
    return cut != null && DateTime.parse(date).isAfter(cut);
  }

  String get _estimateEnd =>
      '${_estimateThrough!.year}年${_estimateThrough!.month}月';

  DateTime _mondayOf(DateTime d) =>
      d.subtract(Duration(days: (d.weekday - DateTime.monday)));

  // 周一开头周的周六 = VIP 期数键（§7.5：只有周六有数据）。
  DateTime _saturdayOf(DateTime d) => _mondayOf(d).add(const Duration(days: 5));

  String _pad(int n) => n.toString().padLeft(2, '0');

  String _anchor() {
    final f = _focus;
    switch (_granularity) {
      case 'month':
        return '${f.year}-${_pad(f.month)}-01';
      case 'vip':
        final s = _saturdayOf(f);
        return '${s.year}${_pad(s.month)}${_pad(s.day)}';
      case 'week':
        final m = _mondayOf(f);
        return '${m.year}-${_pad(m.month)}-${_pad(m.day)}';
      default:
        return '${f.year}-${_pad(f.month)}-${_pad(f.day)}';
    }
  }

  DateTime _viewStart() {
    final f = _focus;
    switch (_granularity) {
      case 'month':
        return DateTime(f.year, f.month, 1);
      case 'week':
      case 'vip':
        return _mondayOf(f);
      default:
        return DateTime(f.year, f.month, f.day);
    }
  }

  // 前后翻页不设时间上限：VIP 是在线期次，月/周/日也允许越过 seed
  // 右删失边界；无数据的月份/周/日显示空态，不把用户锁在 2026-10。
  void _shift(int dir) {
    _userMoved = true;
    setState(() {
      final f = _focus;
      switch (_granularity) {
        case 'month':
          _focus = DateTime(f.year, f.month + dir, 1);
        case 'week':
        case 'vip':
          _focus = f.add(Duration(days: 7 * dir));
        default:
          _focus = f.add(Duration(days: dir));
      }
    });
  }

  void _openDay(DateTime d) {
    setState(() {
      _focus = DateTime(d.year, d.month, d.day);
      _granularity = 'day';
    });
  }

  // ── 年月快速跳转：标题点击打开二维选择器（年横滑行 × 月 4×3 网格）。
  // 点年即时切换（保留月，sheet 不关，可继续点月）；点月跳转并关闭。
  // 年月选择器用固定年范围 2000..2100，不受 seed 右删失限制。

  // 双列滚轮选年月（用户 2026-11-25 定）：CupertinoPicker 拖动即时生效
  //（年列与月列联动，sheet 不关）；日历只需年月精度，不用完整日历选择器。
  Future<void> _pickDate() async {
    final scheme = Theme.of(context).colorScheme;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: scheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => _YearMonthWheel(
        minYear: _pickerMinYear,
        maxYear: _pickerMaxYear,
        initialYear: _focus.year,
        initialMonth: _focus.month,
        onChanged: (y, m) {
          if (mounted) {
            setState(() {
              _userMoved = true;
              _focus = DateTime(y, m, 1);
            });
          }
        },
      ),
    );
  }

  // bounds 随任意一次日历响应到达（ref.listen 回调里 setState 合法）。
  void _applyBounds(CalendarResponse resp) {
    final first = resp.firstDated == null
        ? null
        : DateTime.tryParse(resp.firstDated!);
    final last = resp.lastDated == null
        ? null
        : DateTime.tryParse(resp.lastDated!);
    if (first == null || last == null) return;
    if (first == _boundFirst && last == _boundLast) return;
    setState(() {
      _boundFirst = first;
      _boundLast = last;
      if (!_userMoved) _focus = DateTime(last.year, last.month, 1);
    });
  }

  @override
  void initState() {
    super.initState();
    _vipTabController.addListener(() {
      if (!_vipTabController.indexIsChanging && mounted) {
        setState(
          () => _vipTab = _vipTabController.index == 0 ? 'preorder' : 'vippush',
        );
      }
    });
    _dayScroll.addListener(() {
      final show = _dayScroll.offset > 500;
      if (show != _showTop) setState(() => _showTop = show);
    });
  }

  @override
  void dispose() {
    _vipTabController.dispose();
    _dayScroll.dispose();
    super.dispose();
  }

  String _title() {
    final f = _focus;
    switch (_granularity) {
      case 'month':
        return '${f.year}年${f.month}月';
      case 'week':
        final m = _mondayOf(f);
        final s = m.add(const Duration(days: 6));
        return '${m.month}月${m.day}日 – ${s.month}月${s.day}日';
      case 'vip':
        final s = _saturdayOf(f);
        return '${s.month}月${s.day}日 期（周六）';
      default:
        return '${f.month}月${f.day}日（周${_weekdays[f.weekday - 1]}）';
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isVip = _granularity == 'vip';
    final query = CalendarQuery(
      granularity: _granularity,
      anchor: _anchor(),
      perCell: _granularity == 'day' ? 50 : 3,
    );
    if (!isVip) {
      ref.listen(calendarProvider(query), (_, next) {
        next.whenData(_applyBounds);
      });
    }
    final data = isVip ? null : ref.watch(calendarProvider(query));

    return Scaffold(
      appBar: AppBar(
        title: const Text('发书日历'),
        actions: [
          IconButton(
            icon: const Icon(Icons.insights),
            tooltip: '世代探索',
            onPressed: () => context.push('/eras-explorer'),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 口径标注（docs/14 §1.3 + 样本口径）：本日历聚合的是内置库
            // （seed 收录子集），不是全站新书数；日期是创建时间估计。
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '双层计数：~N = 全平台估计新书  N 内置 = 可点击内置库子集',
                    style: TextStyle(
                      fontSize: 11,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '定年 = nid 锚点内插（中位误差 2 天）；入库日期为估计值，非首章发布日期',
                    style: TextStyle(
                      fontSize: 11,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            // 粒度切换：月/周/VIP（日视图只经点格子下钻进入，不设段；
            // 日视图里点「月」回月网格）
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: SegmentedButton<String>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(value: 'month', label: Text('月')),
                  ButtonSegment(value: 'week', label: Text('周')),
                  ButtonSegment(value: 'vip', label: Text('VIP')),
                ],
                selected: {_granularity},
                onSelectionChanged: (s) => setState(() {
                  final next = s.first;
                  // VIP 是在线期次：首次进入默认当前周，不被 seed
                  // 的最后日期拖回 2026-10。
                  if (next == 'vip' && _granularity != 'vip' && !_userMoved) {
                    _focus = DateTime.now();
                    _userMoved = true;
                  }
                  _granularity = next;
                }),
              ),
            ),
            // 日期导航行（不设时间上限）
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
              child: Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.chevron_left),
                    onPressed: () => _shift(-1),
                  ),
                  Expanded(
                    child: InkWell(
                      onTap: _pickDate,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Text(
                              _title(),
                              style: const TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w600,
                                fontFamily: StrataTokens.serif,
                              ),
                            ),
                            const SizedBox(width: 4),
                            Icon(
                              Icons.expand_more,
                              size: 18,
                              color: scheme.onSurfaceVariant,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.chevron_right),
                    onPressed: () => _shift(1),
                  ),
                ],
              ),
            ),
            // VIP 期次下再分两条官方数据线：预约（编辑精选）/专题（上架书单）。
            // 放在日期导航正下方，与月/周/VIP 粒度段分离。
            if (isVip)
              TabBar(
                controller: _vipTabController,
                tabs: const [
                  Tab(text: '预约'),
                  Tab(text: '专题'),
                ],
                labelStyle: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
                unselectedLabelStyle: const TextStyle(fontSize: 13),
              ),
            // 内容区
            Expanded(
              child: isVip
                  ? _buildVip(scheme)
                  : data!.when(
                      loading: () =>
                          const Center(child: CircularProgressIndicator()),
                      error: (e, _) => Center(child: Text('日历加载失败：$e')),
                      data: (resp) => switch (_granularity) {
                        'month' => _buildMonth(resp, scheme),
                        'week' => _buildWeek(resp, scheme),
                        _ => _buildDay(resp, scheme),
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }

  // ── 月视图：7 列日期格，每格作品数；点有书格子进日视图 ──────────────

  Widget _buildMonth(CalendarResponse resp, ColorScheme scheme) {
    final days = resp.cells;
    if (days.isEmpty) {
      return _empty('本月没有估计发书作品');
    }
    final firstWeekday = DateTime.parse(days.first.date).weekday - 1;
    final total = days.fold<int>(0, (s, c) => s + c.total);
    final uni = days.fold<int>(
      0,
      (s, c) => s + (_suppressUniverse(c.date) ? 0 : c.universe),
    );
    final maxTotal = days.fold<int>(0, (m, c) => c.total > m ? c.total : m);
    final noEst = _noEstimate;
    if (total == 0 && uni == 0) {
      return _empty(
        noEst ? '内置库当月无作品；该月数据不完整，全平台估计只到 $_estimateEnd' : '本月没有估计发书作品',
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
      child: Column(
        children: [
          Row(
            children: [
              for (final w in _weekdays)
                Expanded(
                  child: Text(
                    '周$w',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 11,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Expanded(
            child: GridView.builder(
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 7,
                mainAxisSpacing: 4,
                crossAxisSpacing: 4,
                mainAxisExtent: 64,
              ),
              itemCount: firstWeekday + days.length,
              itemBuilder: (context, i) {
                if (i < firstWeekday) return const SizedBox.shrink();
                final c = days[i - firstWeekday];
                final dayNum = int.parse(c.date.substring(8));
                final has = c.total > 0;
                // 尾部不完整月不估算：种子里即使还有估计数也不展示
                final uni = _suppressUniverse(c.date) ? 0 : c.universe;
                // 幽灵日（有估计、内置 0）：可见且可点——原实现整格透明
                // 不可点，被读成「当天没人发书」（幽灵日进日视图看估计说明）。
                final ghost = !has && uni > 0;
                final heat = maxTotal == 0 ? 0.0 : c.total / maxTotal;
                return GestureDetector(
                  onTap: has || ghost
                      ? () => _openDay(DateTime.parse(c.date))
                      : null,
                  child: Container(
                    decoration: BoxDecoration(
                      color: has
                          ? scheme.primary.withValues(alpha: .05 + .15 * heat)
                          : (ghost
                                ? scheme.primary.withValues(alpha: .035)
                                : Colors.transparent),
                      borderRadius: BorderRadius.circular(8),
                      border: ghost
                          ? Border.all(
                              color: scheme.primary.withValues(alpha: .35),
                            )
                          : null,
                    ),
                    child: Stack(
                      children: [
                        // 日期居中，作为格子主信息。
                        Center(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              '$dayNum',
                              maxLines: 1,
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: has
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                                color: has
                                    ? scheme.onSurface
                                    : scheme.onSurfaceVariant.withValues(
                                        alpha: ghost ? .65 : .45,
                                      ),
                              ),
                            ),
                          ),
                        ),
                        // 数值走对角线：可点开本数左上，全平台估计右下。
                        if (has)
                          Positioned(
                            top: 4,
                            left: 5,
                            child: SizedBox(
                              width: 26,
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                alignment: Alignment.topLeft,
                                child: Text(
                                  '${c.total}',
                                  maxLines: 1,
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    color: scheme.onSurface.withValues(
                                      alpha: .8,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        if (uni > 0)
                          Positioned(
                            right: 5,
                            bottom: 3,
                            child: SizedBox(
                              width: 34,
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                alignment: Alignment.bottomRight,
                                child: Text(
                                  '~$uni',
                                  maxLines: 1,
                                  style: TextStyle(
                                    fontSize: 9,
                                    color: scheme.primary.withValues(
                                      alpha: .85,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 8),
          Center(
            child: Text(
              noEst
                  ? '本月：内置库 $total 本（可点击）· 数据不完整，全平台估计只到 $_estimateEnd'
                  : uni > 0
                  ? '本月：全平台估计 ~$uni 本 · 内置库 $total 本（可点击）'
                  : '本月：内置库 $total 本（可点击）',
              style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }

  // ── 周视图：每日一行 + 前三本迷你卡（conf 徽标），点行进日视图 ────────

  Widget _buildWeek(CalendarResponse resp, ColorScheme scheme) {
    final days = resp.cells;
    final weekUni = days.fold<int>(
      0,
      (s, c) => s + (_suppressUniverse(c.date) ? 0 : c.universe),
    );
    if (days.every((c) => c.total == 0) && weekUni == 0) {
      return _empty(
        _noEstimate ? '内置库本周无作品；该周数据不完整，全平台估计只到 $_estimateEnd' : '本周没有估计发书作品',
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
      itemCount: days.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, i) {
        final c = days[i];
        final d = DateTime.parse(c.date);
        // 2026-11-27 统一：周视图的书行与经典榜单同款行（BookRowTile，
        // 置信度徽标走 trailing 槽）；日期头保留聚合信息，点行进日视图。
        // 「估计」全平台数已删（用户裁定：不显示）。
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            GestureDetector(
              onTap: c.total > 0 ? () => _openDay(d) : null,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(4, 0, 4, 4),
                child: Row(
                  children: [
                    Text(
                      '${d.month}月${d.day}日',
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '（周${_weekdays[d.weekday - 1]}）',
                      style: TextStyle(
                        fontSize: 12,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const Spacer(),
                    if (c.total > 0)
                      Text(
                        '${c.total}本',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: scheme.primary,
                        ),
                      ),
                  ],
                ),
              ),
            ),
            for (final it in c.items)
              BookRowTile(
                item: RankItem.fromJson({
                  'rank': 0,
                  'nid': it.nid,
                  'title': it.title,
                  'author': it.author,
                  'genre': it.genre,
                  'favs': it.favs,
                  'cover_url': it.coverUrl,
                  'est_year': it.estYear,
                  'status': it.status,
                  'price_type': it.priceType,
                  'words': it.words,
                  'clicks': it.clicks,
                  'praises': it.praises,
                  'tags': it.tags,
                }),
              ),
          ],
        );
      },
    );
  }

  // ── 日视图：全量列表（收藏降序），长列表带 back-to-top ───────────────

  Widget _buildDay(CalendarResponse resp, ColorScheme scheme) {
    final day = resp.cells.single;
    final noEst = _suppressUniverse(day.date);
    final uni = noEst ? 0 : day.universe;
    if (day.total == 0 && uni == 0) {
      return _empty(
        noEst ? '内置库当日无作品；该日数据不完整，全平台估计只到 $_estimateEnd' : '当日没有估计发书作品',
      );
    }
    if (day.total == 0) {
      return _empty('内置库当日无可点击作品（全平台估计 ~$uni 本）');
    }
    return Stack(
      children: [
        ListView.separated(
          controller: _dayScroll,
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          itemCount: day.items.length + 1,
          separatorBuilder: (_, _) => const SizedBox(height: 4),
          itemBuilder: (context, i) {
            if (i == day.items.length) {
              return Center(
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    // 2026-11-27：全平台「估计」数已删（用户裁定），
                    // 只显示内置库口径。
                    '— 内置库 ${day.total} 本，按收藏排序 —',
                    style: TextStyle(
                      fontSize: 11,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              );
            }
            final it = day.items[i];
            return _CalendarBookRow(
              item: it,
              onOpen: () => context.push('/book/${it.nid}'),
            );
          },
        ),
        if (_showTop)
          Positioned(
            right: 16,
            bottom: 24,
            child: BackToTop(
              onTap: () => _dayScroll.animateTo(
                0,
                duration: const Duration(milliseconds: 400),
                curve: Curves.easeOut,
              ),
            ),
          ),
      ],
    );
  }

  // ── VIP 视图（docs/14 §1.5）：同一周六期次的两条官方在线数据线并列。
  //  ① 预约层 = PreOrder.ashx 编辑精选（预定签约升 VIP 周，含 intro/主编推荐）
  //  ② 专题层 = vipPush H5 直出书单（当周上架全书，仅标题/封面/分类/标签）
  // 口径红线（sfacg-endpoints §7.5）：date 是预定签约升 VIP 周，不是首发日，
  // 与 est_date「入库日期（估计）」分列展示、不得互推。─────────────────

  Widget _buildVip(ColorScheme scheme) {
    final sat = _saturdayOf(_focus);
    final key = '${sat.year}${_pad(sat.month)}${_pad(sat.day)}';
    final rows = <Widget>[];
    if (_vipTab == 'preorder') {
      final preorder = ref.watch(preorderProvider(key));
      rows.add(_vipSectionHead('签约升 VIP 预告', '官方编辑精选 · 预定升 VIP 周', scheme));
      rows.addAll(_preorderRows(preorder, scheme, key));
    } else {
      final vippush = ref.watch(vipPushProvider(key));
      rows.add(_vipSectionHead('新书上架专题', '官方 vipPush 书单 · 同一期', scheme));
      rows.addAll(_vippushRows(vippush, scheme, key));
    }
    rows.add(_vipFooter(key, scheme));
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
      itemCount: rows.length,
      separatorBuilder: (_, _) => const SizedBox(height: 4),
      itemBuilder: (_, i) => rows[i],
    );
  }

  Widget _vipSectionHead(String title, String sub, ColorScheme scheme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 12, 4, 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          Text(
            title,
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              fontFamily: StrataTokens.serif,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              sub,
              textAlign: TextAlign.end,
              style: TextStyle(fontSize: 10.5, color: scheme.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }

  /// 库外书点击先 rank-seed 预写收录，再进详情页自动 refresh 补全（docs/08）。
  Future<void> _openVipBook({
    required BuildContext context,
    required int nid,
    required String title,
    required String cover,
    required bool inSeed,
  }) async {
    if (!inSeed) {
      try {
        final handle = await ref.read(bootProvider.future);
        await handle.api.rankSeed(nid: nid, title: title, coverUrl: cover);
      } catch (_) {
        // 预写失败也进详情：详情页会自行报错可重试。
      }
    }
    if (context.mounted) context.push('/book/$nid');
  }

  List<Widget> _preorderRows(
    AsyncValue<PreorderResponse> data,
    ColorScheme scheme,
    String key,
  ) {
    return data.when(
      loading: () => [
        const Padding(
          padding: EdgeInsets.all(16),
          child: Center(child: CircularProgressIndicator()),
        ),
      ],
      error: (e, _) => [
        _vipError(
          scheme,
          '预告加载失败：$e',
          () => ref.invalidate(preorderProvider(key)),
        ),
      ],
      data: (resp) => resp.items.isEmpty
          ? [_vipEmpty(scheme, '该周没有签约升 VIP 预告')]
          : [
              for (final it in resp.items)
                _PreorderRow(
                  item: it,
                  onOpen: () => _openVipBook(
                    context: context,
                    nid: it.nid,
                    title: it.title,
                    cover: it.cover ?? '',
                    inSeed: it.inSeed,
                  ),
                ),
            ],
    );
  }

  List<Widget> _vippushRows(
    AsyncValue<VipPushResponse> data,
    ColorScheme scheme,
    String key,
  ) {
    return data.when(
      loading: () => [
        const Padding(
          padding: EdgeInsets.all(16),
          child: Center(child: CircularProgressIndicator()),
        ),
      ],
      error: (e, _) => [
        _vipError(
          scheme,
          '专题加载失败：$e',
          () => ref.invalidate(vipPushProvider(key)),
        ),
      ],
      data: (resp) => resp.items.isEmpty
          ? [_vipEmpty(scheme, '该周没有上架专题（页面为空或未发布）')]
          : [
              for (final it in resp.items)
                _VipPushRow(
                  item: it,
                  onOpen: () => _openVipBook(
                    context: context,
                    nid: it.nid,
                    title: it.title,
                    cover: it.cover,
                    inSeed: it.inSeed,
                  ),
                ),
            ],
    );
  }

  Widget _vipEmpty(ColorScheme scheme, String msg) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 12),
    child: Text(
      msg,
      textAlign: TextAlign.center,
      style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
    ),
  );

  Widget _vipError(ColorScheme scheme, String msg, VoidCallback onRetry) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          children: [
            Text(
              msg,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 11.5, color: scheme.error),
            ),
            TextButton(onPressed: onRetry, child: const Text('重试')),
          ],
        ),
      );

  Widget _vipFooter(String key, ColorScheme scheme) {
    final isPreorder = _vipTab == 'preorder';
    final url = isPreorder
        ? 'https://pages.sfacg.com/h5/general/preorder-$key.html?type=android'
        : 'https://pages.sfacg.com/h5/general/vipPush$key.html?type=android';
    final label = isPreorder ? '打开官方预告页' : '打开官方上架专题页';
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        children: [
          Text(
            '— $key 期 · 预定签约升 VIP 周（在线数据，非首发/入库日）—',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
          ),
          TextButton.icon(
            onPressed: () =>
                launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication),
            icon: const Icon(Icons.open_in_new, size: 14),
            label: Text(label, style: const TextStyle(fontSize: 11)),
          ),
        ],
      ),
    );
  }

  Widget _empty(String msg) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.event_available_outlined,
            size: 56,
            color: scheme.onSurfaceVariant.withValues(alpha: .5),
          ),
          const SizedBox(height: 12),
          Text(
            msg,
            style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}

/// 日视图行卡：封面 + 标题/作者/题材 + 收藏数 + est_conf 精度徽标。
class _CalendarBookRow extends StatelessWidget {
  final CalendarItem item;
  final VoidCallback onOpen;

  const _CalendarBookRow({required this.item, required this.onOpen});

  @override
  Widget build(BuildContext context) {
    // 2026-11-26 统一：日历书行与经典榜单同款行（BookRowTile），
    // 定年置信度徽标收进右侧 trailing 槽。
    return BookRowTile(
      item: RankItem.fromJson({
        'rank': 0,
        'nid': item.nid,
        'title': item.title,
        'author': item.author,
        'genre': item.genre,
        'favs': item.favs,
        'cover_url': item.coverUrl,
      }),
      onTap: onOpen,
    );
  }
}

/// VIP 签约升卡（docs/14 §1.5）：第一行经典榜单行（BookRowTile，主编
/// 推荐徽标走 trailing），第二行完整 intro 容器（官方 <br> 转换行，不截断）；
/// 库外书点击先 rank-seed 预写收录再进详情页（详情页 words==null 自动
/// refresh 补全），不再单独用 chip 标注库外。
class _PreorderRow extends StatelessWidget {
  final PreorderItem item;
  final VoidCallback onOpen;

  const _PreorderRow({required this.item, required this.onOpen});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final author = item.inSeed && (item.inLibAuthor?.isNotEmpty ?? false)
        ? item.inLibAuthor!
        : null;
    // 官方 intro 是内嵌 <br> 的 HTML 片段，转真实换行后全文展示。
    final intro = item.intro.replaceAll(RegExp(r'<br\s*/?>'), '\n').trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        BookRowTile(
          item: RankItem.fromJson({
            'rank': 0,
            'nid': item.nid,
            'title': item.title,
            // author 可空（库外预购无作者）：空串走通用行的空段跳过，
            // 不用 null-aware element——RankItem.fromJson 的 author 是
            // required String，键缺失会 cast 崩。
            'author': author ?? '',
            'favs': item.inLibFavs ?? 0,
            'cover_url': item.cover,
            'tags': item.tags,
          }),
          trailing: item.isMainPush ? const _VipBadge() : null,
          onTap: onOpen,
        ),
        if (intro.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: scheme.onSurface.withValues(alpha: .04),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                intro,
                style: TextStyle(
                  fontSize: 11.5,
                  height: 1.5,
                  color: scheme.onSurface.withValues(alpha: .85),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// VIP 上架专题行（vipPush H5）：上游无作者/intro，用题材 + 标签作副标题；
/// 库外书点击同预告层 rank-seed 预写收录，不单独用 chip 标注。
class _VipPushRow extends StatelessWidget {
  final VipPushItem item;
  final VoidCallback onOpen;

  const _VipPushRow({required this.item, required this.onOpen});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final tags = <String>[if (item.genre.isNotEmpty) item.genre, ...item.tags];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        BookRowTile(
          item: RankItem.fromJson({
            'rank': 0,
            'nid': item.nid,
            'title': item.title,
            'author': item.inLibAuthor ?? '',
            'favs': item.inLibFavs ?? 0,
            'cover_url': item.cover,
            'tags': tags,
          }),
          onTap: onOpen,
        ),
        if (tags.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
            child: Text(
              tags.join(' · '),
              style: TextStyle(fontSize: 10.5, color: scheme.onSurfaceVariant),
            ),
          ),
      ],
    );
  }
}

/// 主编推荐徽标（isMainPush=true 才显示；无对应 else 形态）。
class _VipBadge extends StatelessWidget {
  const _VipBadge();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: scheme.primary.withValues(alpha: .12),
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: scheme.primary.withValues(alpha: .5)),
      ),
      child: Text(
        '主编推荐',
        style: TextStyle(fontSize: 10, color: scheme.primary),
      ),
    );
  }
}

/// 双列滚轮选年月（CupertinoPicker）：拖动即时切换（年月联动，sheet 不
/// 关）；年范围固定 2000..2100（不按 seed 右删失禁用）。
class _YearMonthWheel extends StatefulWidget {
  final int minYear;
  final int maxYear;
  final int initialYear;
  final int initialMonth;
  final void Function(int year, int month) onChanged;

  const _YearMonthWheel({
    required this.minYear,
    required this.maxYear,
    required this.initialYear,
    required this.initialMonth,
    required this.onChanged,
  });

  @override
  State<_YearMonthWheel> createState() => _YearMonthWheelState();
}

class _YearMonthWheelState extends State<_YearMonthWheel> {
  late final FixedExtentScrollController _year = FixedExtentScrollController(
    initialItem: widget.initialYear - minYear,
  );
  late final FixedExtentScrollController _month = FixedExtentScrollController(
    initialItem: widget.initialMonth - 1,
  );
  late int _yearItem = _year.selectedItem;
  late int _monthItem = _month.selectedItem;

  int get minYear => widget.minYear;

  @override
  void dispose() {
    _year.dispose();
    _month.dispose();
    super.dispose();
  }

  void _emit() => widget.onChanged(minYear + _yearItem, _monthItem + 1);

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final itemStyle = TextStyle(fontSize: 17, color: scheme.onSurface);
    return SafeArea(
      child: SizedBox(
        height: 210,
        child: Row(
          children: [
            Expanded(
              child: CupertinoPicker(
                scrollController: _year,
                itemExtent: 42,
                useMagnifier: true,
                magnification: 1.08,
                onSelectedItemChanged: (i) {
                  _yearItem = i;
                  _emit();
                },
                children: [
                  for (int y = widget.minYear; y <= widget.maxYear; y++)
                    // 子项高度必须等于 itemExtent，否则选中项相对高亮中央
                    // 逐项累积偏移（真机复现的错位根因）。
                    SizedBox(
                      height: 42,
                      child: Center(child: Text('$y', style: itemStyle)),
                    ),
                ],
              ),
            ),
            Expanded(
              child: CupertinoPicker(
                scrollController: _month,
                itemExtent: 42,
                useMagnifier: true,
                magnification: 1.08,
                onSelectedItemChanged: (i) {
                  _monthItem = i;
                  _emit();
                },
                children: [
                  for (int m = 1; m <= 12; m++)
                    SizedBox(
                      height: 42,
                      child: Center(child: Text('$m 月', style: itemStyle)),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
