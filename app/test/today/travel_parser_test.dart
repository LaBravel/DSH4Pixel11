// 行程解析器（`lib/today/travel/travel_parser.dart`）。
//
// 两类样本都在这里：
//   1. **合成样本** —— 覆盖常见措辞（航旅纵横 / 携程 / 12306 / 美团 / 航司短信 / 酒店短信）；
//   2. **真实样本** —— 真机短信样本（姓名、票号、航班号、链接已脱敏），
//      它们抓出了三个真缺陷：`to` 末尾带「的」、`from` 前面带「您预订的从」、
//      以及一条中国移动权益短信被当成了酒店订单。
//
// 加样本的规矩：**只加样本，不改判定的宽严**。真机再出现漏判/误判，先在这里加一条
// 能复现的原文，再改代码。

import 'package:dsh_app/today/travel/travel_item.dart';
import 'package:dsh_app/today/travel/travel_parser.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('合成样本', () {
    test('航旅纵横：航班号 + 月日 + 时分', () {
      final item = parseTravelNotice(
        text: '您的MU5137航班将于12月3日 08:30从深圳宝安T3起飞，请提前2小时到达机场办理值机',
        sourcePackage: 'com.umetrip.android.msky.app',
        capturedAtMs: 1000,
      );
      expect(item?.kind, TravelKind.flight);
      expect(item?.code, 'MU5137');
      expect(item?.clock, '08:30');
      expect(item?.month, 12);
      expect(item?.day, 3);
    });

    test('携程：航线 + 航班号（CZ 不能被当成车次）', () {
      final item = parseTravelNotice(
        text: '【携程】您预订的12月3日 CZ3456 深圳-北京 航班已出票，起飞08:30',
        sourcePackage: 'ctrip.android.view',
        capturedAtMs: 2000,
      );
      expect(item?.kind, TravelKind.flight);
      expect(item?.code, 'CZ3456');
      expect(item?.from, '深圳');
      expect(item?.to, '北京');
    });

    test('12306：一个"车次"字样都没有也能认出来', () {
      final item = parseTravelNotice(
        text: '您已购12月3日G1234次 深圳北站09:00开，请凭身份证进站',
        sourcePackage: 'com.MobileTicket',
        capturedAtMs: 3000,
      );
      expect(item?.kind, TravelKind.train);
      expect(item?.code, 'G1234');
      expect(item?.clock, '09:00');
    });

    test('美团：酒店名去掉"您预订的"前缀', () {
      final item = parseTravelNotice(
        text: '【美团】您预订的深圳南山希尔顿酒店 12月3日入住，12月5日离店',
        sourcePackage: 'com.sankuai.meituan',
        capturedAtMs: 4000,
      );
      expect(item?.kind, TravelKind.hotel);
      expect(item?.place, '深圳南山希尔顿酒店');
    });

    test('广告与无关通知一律不收', () {
      for (final text in const [
        '机票低至99元，点击抢购',
        '酒店满300减50，速来',
        '您有一张未使用的MU5137机票', // 有编号但没有日期：无法安排
        '微信支付收款1.00元',
        '【顺丰】您的快递已到菜鸟驿站',
      ]) {
        expect(
          parseTravelNotice(text: text, sourcePackage: 'x', capturedAtMs: 1),
          isNull,
          reason: text,
        );
      }
    });

    test('同一张票的多条通知去重', () {
      final items = parseTravelNotices([
        (text: '您的MU5137航班将于12月3日 08:30从深圳宝安T3起飞', title: null, pkg: 'a', atMs: 900),
        (text: 'MU5137 值机已开放，12月3日 08:30 起飞', title: null, pkg: 'b', atMs: 500),
        (text: '【携程】12月3日 CZ3456 深圳-北京 航班已出票', title: null, pkg: 'c', atMs: 700),
      ]);
      expect(items.length, 2);
    });

    test('一行人话', () {
      final item = parseTravelNotice(
        text: '【携程】12月3日 CZ3456 深圳-北京 航班已出票 起飞08:30',
        sourcePackage: 'c',
        capturedAtMs: 1,
      );
      expect(item?.line, '12月3日 08:30 · 航班 CZ3456 · 深圳→北京');
    });
  });

  group('真实样本（已脱敏）', () {
    test('飞猪航班提醒：to 末尾的「的」要剥掉', () {
      final item = parseTravelNotice(
        text:
            '【飞猪】航班关注提醒：您2026-11-27泉州到北京的NS1234航班预计起飞时间需重点关注，'
            '值机等相关手续仍为计划起飞时间19:40前30分钟截止办理。请关注航司和机场通知。'
            '查看行程https://a.feizhu.com/xxxxxxxx。',
        sourcePackage: 'sms',
        capturedAtMs: 1795778451447,
      );
      expect(item?.kind, TravelKind.flight);
      expect(item?.code, 'NS1234');
      expect(item?.from, '泉州');
      expect(item?.to, '北京');
      expect(item?.month, 11);
      expect(item?.day, 27);
    });

    test('中国联合航空出票：from 前面的「您预订的从」要剥掉', () {
      final item = parseTravelNotice(
        text:
            '【中国联合航空】您预订的从北京大兴到泉州晋江，KN5678航班已出票。'
            '计划起飞时间：2026-12-01 09:15，计划到达时间：2026-12-01 14:10。'
            '旅客：张三，票号：8220000000000。',
        sourcePackage: 'sms',
        capturedAtMs: 1795744710138,
      );
      expect(item?.code, 'KN5678');
      expect(item?.from, '北京大兴');
      expect(item?.to, '泉州晋江');
      expect(item?.clock, '09:15');
    });

    test('中国移动权益短信（提到"酒店景区优惠"）不是行程', () {
      final item = parseTravelNotice(
        text:
            '【全球通专属权益】尊敬的全球通客户，邀您参与星动日活动，热门权益天天有，'
            '咪咕音乐、哔哩哔哩会员等权益16选1，11月26-28日更有机会开HUAWEI Mate 80手机等盲盒大奖！'
            '此外，我们还为您提供酒店景区优惠、国际漫游流量包等出行礼遇，'
            '您还可以参与逐马计划，有机会赢得武汉、扬州等热门马拉松名额。',
        sourcePackage: 'sms',
        capturedAtMs: 1795680700023,
      );
      expect(item, isNull);
    });
  });
}
