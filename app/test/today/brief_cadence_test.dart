// 早报触发时刻的判据（`lib/today/brief/brief_cadence.dart`）。
//
// 这段逻辑是整条生成链路里唯一能确定性测的部分：跨零点、错过时刻、今天发过、
// 晚上太晚不补。模型/引擎/真机那些环节测不到这里，所以这里必须测全。

import 'package:dsh_app/today/brief/brief_cadence.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  DateTime at(int hour, int minute, {int day = 2}) => DateTime(2026, 12, day, hour, minute);

  group('briefDue', () {
    test('07:29 还没到点', () {
      expect(briefDue(now: at(7, 29), requestedToday: false), BriefDue.beforeWindow);
    });

    test('07:30 整点就该发', () {
      expect(briefDue(now: at(7, 30), requestedToday: false), BriefDue.fire);
    });

    test('中午补发仍然算今天这一份', () {
      expect(briefDue(now: at(12, 0), requestedToday: false), BriefDue.fire);
    });

    test('今天发过就再也不发（幂等不看时刻）', () {
      expect(briefDue(now: at(7, 30), requestedToday: true), BriefDue.alreadyToday);
      expect(briefDue(now: at(21, 59), requestedToday: true), BriefDue.alreadyToday);
      expect(briefDue(now: at(0, 5), requestedToday: true), BriefDue.alreadyToday);
    });

    test('21:59 还补，22:00 起不补（不把"今天的早报"发到深夜）', () {
      expect(briefDue(now: at(21, 59), requestedToday: false), BriefDue.fire);
      expect(briefDue(now: at(22, 0), requestedToday: false), BriefDue.tooLate);
      expect(briefDue(now: at(23, 50), requestedToday: false), BriefDue.tooLate);
    });

    test('凌晨零点到 07:29 都不发（那是"今天的开场"，不是"昨天的补发"）', () {
      expect(briefDue(now: at(0, 1), requestedToday: false), BriefDue.beforeWindow);
      expect(briefDue(now: at(3, 0), requestedToday: false), BriefDue.beforeWindow);
    });

    test('UTC 输入按本地时区判（`toLocal` 而不是直接比 UTC）', () {
      final local = at(7, 30);
      expect(briefDue(now: local.toUtc(), requestedToday: false), BriefDue.fire);
    });
  });

  group('nextBriefMoment', () {
    test('还没到点：就是今天 07:30', () {
      expect(nextBriefMoment(DateTime(2026, 12, 2, 6, 0)), DateTime(2026, 12, 2, 7, 30));
    });

    test('已经过点：明天 07:30', () {
      expect(nextBriefMoment(DateTime(2026, 12, 2, 9, 0)), DateTime(2026, 12, 3, 7, 30));
    });

    test('跨月/跨年边界落在下一个月的第一天', () {
      expect(nextBriefMoment(DateTime(2026, 12, 31, 23, 0)), DateTime(2027, 1, 1, 7, 30));
    });

    test('nextBriefMoment 之后再判一次必然是 beforeWindow', () {
      final next = nextBriefMoment(DateTime(2026, 12, 2, 23, 0));
      expect(briefDue(now: next.subtract(const Duration(minutes: 1)), requestedToday: false), BriefDue.beforeWindow);
      expect(briefDue(now: next, requestedToday: false), BriefDue.fire); // 到点那一刻算今天
    });
  });
}
