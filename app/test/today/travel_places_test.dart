// 常在地（`lib/today/travel/travel_places.dart`）。
//
// 这组测试的由来：用户真机填写的是**完整地址**「北京市朝阳区幸福路1号」，
// 而第一版 `cityOf` 只认「北京」这种纯城市名，于是"家在北京"完全匹配不上
// 行程里的「北京」/「北京大兴」，回家照样被当成出差。

import 'package:dsh_app/today/travel/travel_places.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('cityOf', () {
    test('完整地址取到市级为止', () {
      expect(cityOf('北京市朝阳区幸福路1号'), '北京');
      expect(cityOf('广东省深圳市南山区科技园'), '广东');
      expect(cityOf('上海市浦东新区'), '上海');
    });

    test('站点 / 机场名去掉尾巴', () {
      expect(cityOf('深圳北'), '深圳');
      expect(cityOf('深圳宝安机场'), '深圳宝安');
      expect(cityOf('首都机场T3'), '首都');
    });

    test('纯城市名原样保留', () {
      expect(cityOf('北京'), '北京');
      expect(cityOf(' 上海 '), '上海');
    });

    test('空输入', () {
      expect(cityOf(null), isNull);
      expect(cityOf('   '), isNull);
    });
  });

  group('KnownPlaces', () {
    const places = KnownPlaces(home: '北京市朝阳区幸福路1号', work: '北京');

    test('完整地址的家能匹配行程里的城市与到达地写法', () {
      expect(places.isHome('北京'), isTrue);
      expect(places.isHome('北京大兴'), isTrue); // 前缀包含
      expect(places.isHome('上海'), isFalse);
    });

    test('公司同样按城市比', () {
      expect(places.isWork('北京'), isTrue);
      expect(places.isWork('广州'), isFalse);
    });

    test('tagOf 先判家再判公司', () {
      expect(places.tagOf('北京'), PlaceTag.home);
      expect(places.tagOf('深圳'), isNull);
    });

    test('没填就是空', () {
      const empty = KnownPlaces();
      expect(empty.isEmpty, isTrue);
      expect(empty.tagOf('北京'), isNull);
      expect(empty.isKnownCity('北京'), isFalse);
    });
  });
}
