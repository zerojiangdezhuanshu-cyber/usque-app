import 'package:flutter_test/flutter_test.dart';
import 'package:usque/models/chain_country_group.dart';

void main() {
  group('chainCountryGroupForName', () {
    test('Chinese country and city names', () {
      expect(chainCountryGroupForName('日本-TCP-01').label, '日本组');
      expect(chainCountryGroupForName('东京家宽 UDP').key, 'JP');
      expect(chainCountryGroupForName('大阪-02.ovpn').key, 'JP');
      expect(
        chainCountryGroupForName('210.250.96.123-TCP-日本高知县高知市').key,
        'JP',
      );
      expect(chainCountryGroupForName('59.135.146.174-UDP-日本爱媛县新居浜市').key, 'JP');
      expect(chainCountryGroupForName('徳島-01').key, 'JP');
      expect(chainCountryGroupForName('北海道札幌').key, 'JP');
      expect(chainCountryGroupForName('香港-01').label, '香港组');
      expect(chainCountryGroupForName('九龙家宽').key, 'HK');
      expect(chainCountryGroupForName('台湾台北').key, 'TW');
      expect(chainCountryGroupForName('美国洛杉矶').key, 'US');
      expect(chainCountryGroupForName('韩国首尔').key, 'KR');
      expect(chainCountryGroupForName('新加坡-01').key, 'SG');
      expect(chainCountryGroupForName('英国伦敦').key, 'GB');
      expect(chainCountryGroupForName('德国法兰克福').key, 'DE');
      expect(chainCountryGroupForName('法国巴黎').key, 'FR');
      expect(chainCountryGroupForName('加拿大多伦多').key, 'CA');
      expect(chainCountryGroupForName('澳大利亚悉尼').key, 'AU');
      expect(chainCountryGroupForName('澳洲墨尔本').key, 'AU');
      expect(chainCountryGroupForName('荷兰阿姆斯特丹').key, 'NL');
      expect(chainCountryGroupForName('印度孟买').key, 'IN');
      expect(chainCountryGroupForName('巴西圣保罗').key, 'BR');
    });

    test('longer name wins at the same position', () {
      // 印度尼西亚 starts with 印度 but is Indonesia, not India.
      expect(chainCountryGroupForName('印度尼西亚雅加达').key, 'ID');
    });

    test('the place named first wins', () {
      expect(chainCountryGroupForName('香港-日本中转').key, 'HK');
      expect(chainCountryGroupForName('日本-香港中转').key, 'JP');
      expect(chainCountryGroupForName('Tokyo-Hong Kong').key, 'JP');
    });

    test('English country and city names', () {
      expect(chainCountryGroupForName('Japan Tokyo 01').key, 'JP');
      expect(chainCountryGroupForName('tokyo_udp').key, 'JP');
      expect(chainCountryGroupForName('osaka-2').key, 'JP');
      expect(chainCountryGroupForName('Hong Kong 01').key, 'HK');
      expect(chainCountryGroupForName('hongkong-hk').key, 'HK');
      expect(chainCountryGroupForName('Taipei TW').key, 'TW');
      expect(chainCountryGroupForName('United States - Ashburn').key, 'US');
      expect(chainCountryGroupForName('seoul-kr').key, 'KR');
      expect(chainCountryGroupForName('Singapore 01').key, 'SG');
      expect(chainCountryGroupForName('London UK').key, 'GB');
      expect(chainCountryGroupForName('frankfurt-de').key, 'DE');
      expect(chainCountryGroupForName('Paris FR').key, 'FR');
      expect(chainCountryGroupForName('Toronto Canada').key, 'CA');
      expect(chainCountryGroupForName('sydney-au').key, 'AU');
      expect(chainCountryGroupForName('Amsterdam NL').key, 'NL');
      expect(chainCountryGroupForName('Mumbai India').key, 'IN');
      expect(chainCountryGroupForName('Sao Paulo BR').key, 'BR');
    });

    test('ISO codes, bare and with digits', () {
      expect(chainCountryGroupForName('JP-01').key, 'JP');
      expect(chainCountryGroupForName('jp01').key, 'JP');
      expect(chainCountryGroupForName('hk-2').key, 'HK');
      expect(chainCountryGroupForName('TW_03').key, 'TW');
      expect(chainCountryGroupForName('us-east-1').key, 'US');
      expect(chainCountryGroupForName('USA-01').key, 'US');
      expect(chainCountryGroupForName('UK-01').key, 'GB');
      expect(chainCountryGroupForName('JPN-01').key, 'JP');
      expect(chainCountryGroupForName('IN-01').key, 'IN');
      expect(chainCountryGroupForName('in01').key, 'IN');
      expect(chainCountryGroupForName('CA-01').key, 'CA');
      expect(chainCountryGroupForName('ca01').key, 'CA');
    });

    test('ordinary words are not codes', () {
      // Bare lower-case `in` / `ca` / `it` are words, not countries.
      expect(chainCountryGroupForName('in the office').key, 'OTHER');
      expect(chainCountryGroupForName('ca tunnel').key, 'OTHER');
      expect(chainCountryGroupForName('it-vpn').key, 'OTHER');
      expect(chainCountryGroupForName('Office tunnel').label, '其他组');
      expect(chainCountryGroupForName('').key, 'OTHER');
      expect(chainCountryGroupForName('   ').key, 'OTHER');
      expect(chainCountryGroupForName('192.168.1.1-TCP-1194').key, 'OTHER');
    });

    test('flag emoji name the group', () {
      expect(chainCountryGroupForName('🇯🇵 01').key, 'JP');
      expect(chainCountryGroupForName('🇭🇰 home').key, 'HK');
    });
  });

  group('groupChainProfilesByCountry', () {
    test('groups are auto-created, ordered, and keep library order', () {
      final groups = groupChainProfilesByCountry<String>(
        [
          '香港-01',
          '日本东京-01',
          'Office tunnel',
          '日本大阪-02',
          'JP-03',
          '美国-01',
          '香港-02',
        ],
        (name) => name,
      );
      expect(groups.map((entry) => entry.group.label), [
        '日本组',
        '香港组',
        '美国组',
        '其他组',
      ]);
      expect(groups.first.items, ['日本东京-01', '日本大阪-02', 'JP-03']);
      expect(groups[1].items, ['香港-01', '香港-02']);
      expect(groups.last.items, ['Office tunnel']);
    });

    test('no profiles, no groups', () {
      expect(
        groupChainProfilesByCountry<String>(const [], (name) => name),
        isEmpty,
      );
    });

    test('one page of rows per group is 30', () {
      expect(chainGroupPageSize, 30);
    });
  });
}
