/// Country grouping for chain-proxy configurations, parsed from the
/// configuration (file/profile) name alone.
///
/// Names such as `日本东京-TCP`, `210.250.96.123-TCP-日本高知县高知市`,
/// `HK-01`, `tokyo_udp` or `香港九龙` land in 日本组 / 香港组 and so on.
/// Anything unrecognised lands in [chainOtherCountryGroup]; a group only
/// exists when at least one configuration belongs to it.
library;

/// How many rows one expanded group builds before “显示更多”.
const int chainGroupPageSize = 30;

/// One auto-created country group, e.g. key `JP`, label `日本组`.
class ChainCountryGroup {
  const ChainCountryGroup({
    required this.key,
    required this.label,
    required this.sortOrder,
  });

  /// ISO-style code (`JP`, `HK`, …) or `OTHER`.
  final String key;

  /// Chinese group label shown in the list header, e.g. `日本组`.
  final String label;

  /// Display order: common destinations first, [chainOtherCountryGroup] last.
  final int sortOrder;

  @override
  bool operator ==(Object other) =>
      other is ChainCountryGroup && other.key == key;

  @override
  int get hashCode => key.hashCode;

  @override
  String toString() => 'ChainCountryGroup($key, $label)';
}

/// Configurations whose name names no known country or city.
const ChainCountryGroup chainOtherCountryGroup = ChainCountryGroup(
  key: 'OTHER',
  label: '其他组',
  sortOrder: 1 << 20,
);

/// A group plus its configurations, in their original library order.
class ChainProfileGroup<T> {
  const ChainProfileGroup({required this.group, required this.items});

  final ChainCountryGroup group;
  final List<T> items;
}

/// Groups [items] by the country parsed from each item's name.
///
/// Groups come back in [ChainCountryGroup.sortOrder] order (日本组 first,
/// 其他组 last); items keep their original order inside a group. Empty
/// groups are never created.
List<ChainProfileGroup<T>> groupChainProfilesByCountry<T>(
  Iterable<T> items,
  String Function(T item) nameOf,
) {
  final byKey = <String, ChainProfileGroup<T>>{};
  for (final item in items) {
    final group = chainCountryGroupForName(nameOf(item));
    byKey
        .putIfAbsent(
          group.key,
          () => ChainProfileGroup<T>(group: group, items: <T>[]),
        )
        .items
        .add(item);
  }
  final groups = byKey.values.toList()
    ..sort((a, b) {
      final byOrder = a.group.sortOrder.compareTo(b.group.sortOrder);
      return byOrder != 0 ? byOrder : a.group.key.compareTo(b.group.key);
    });
  return groups;
}

/// The country group a configuration [name] belongs to.
///
/// Chinese country/city names, English country/city names, ISO codes
/// (`JP`, `hk01`, `USA`, …) and flag emoji are recognised. When several
/// places are named, the one named first wins (`香港-日本中转` is 香港组);
/// at the same position the longer name wins (`印度尼西亚` is not 印度组).
/// Bounded memo: grouping runs on every list rebuild, and one name scan
/// walks hundreds of keywords. Names are configuration labels, so the
/// working set is small; clearing at the cap keeps memory bounded.
final Map<String, ChainCountryGroup> _groupByNameCache = {};

ChainCountryGroup chainCountryGroupForName(String name) {
  // A pasted config body as a "name" must not be retained as a cache key.
  if (name.length > 512) return _chainCountryGroupForName(name);
  final cached = _groupByNameCache[name];
  if (cached != null) return cached;
  final result = _chainCountryGroupForName(name);
  if (_groupByNameCache.length >= 4096) _groupByNameCache.clear();
  _groupByNameCache[name] = result;
  return result;
}

ChainCountryGroup _chainCountryGroupForName(String name) {
  if (name.trim().isEmpty) return chainOtherCountryGroup;
  var bestIndex = -1;
  var bestLength = -1;
  ChainCountryGroup? best;
  void consider(int index, int length, ChainCountryGroup group) {
    if (index < 0) return;
    if (best == null ||
        index < bestIndex ||
        (index == bestIndex && length > bestLength)) {
      bestIndex = index;
      bestLength = length;
      best = group;
    }
  }

  for (final definition in _definitions) {
    for (final keyword in definition.chinese) {
      consider(name.indexOf(keyword), keyword.length, definition.group);
    }
  }
  final lower = name.toLowerCase();
  for (final definition in _definitions) {
    for (final keyword in definition.english) {
      consider(
        _wordIndex(lower, keyword),
        keyword.length,
        definition.group,
      );
    }
  }
  for (final match in _tokenPattern.allMatches(name)) {
    final token = match.group(0)!;
    final split = _tokenSplit.firstMatch(token)!;
    final letters = split.group(1)!;
    final hasDigits = split.group(2)!.isNotEmpty;
    if (letters.length < 2 || letters.length > 3) continue;
    // A bare lower-case code only counts when it cannot be an ordinary
    // word: `jp-01` is Japan, but `in` / `ca` / `it` / `at` are words, so
    // those need capitals (`IN-01`) or digits (`in01`).
    final bare = !hasDigits;
    if (bare &&
        letters != letters.toUpperCase() &&
        !_safeLowerCodes.contains(letters.toLowerCase())) {
      continue;
    }
    final group = _byCode[letters.toUpperCase()];
    if (group != null) consider(match.start, letters.length, group);
  }
  // Flag emoji: a pair of regional indicators spells the ISO code.
  var offset = 0;
  int? pending;
  var pendingOffset = 0;
  for (final rune in name.runes) {
    if (rune >= 0x1F1E6 && rune <= 0x1F1FF) {
      final letter = rune - 0x1F1E6;
      if (pending == null) {
        pending = letter;
        pendingOffset = offset;
      } else {
        final code = String.fromCharCodes([0x41 + pending, 0x41 + letter]);
        final group = _byCode[code];
        if (group != null) consider(pendingOffset, 4, group);
        pending = null;
      }
    } else {
      pending = null;
    }
    offset += rune > 0xFFFF ? 2 : 1;
  }
  return best ?? chainOtherCountryGroup;
}

/// Index of [keyword] in [lower] as a whole word (letters may not touch it,
/// so `tokyo01` matches but `tokyolab` and `nara` inside a word do not),
/// or -1.
int _wordIndex(String lower, String keyword) {
  var from = 0;
  while (true) {
    final index = lower.indexOf(keyword, from);
    if (index < 0) return -1;
    final before = index == 0 ? 0 : lower.codeUnitAt(index - 1);
    final afterIndex = index + keyword.length;
    final after = afterIndex >= lower.length
        ? 0
        : lower.codeUnitAt(afterIndex);
    bool isLetter(int unit) => unit >= 0x61 && unit <= 0x7A;
    if (!isLetter(before) && !isLetter(after)) return index;
    from = index + 1;
  }
}

final RegExp _tokenPattern = RegExp(r'[A-Za-z]+[0-9]*');
final RegExp _tokenSplit = RegExp(r'^([A-Za-z]+)([0-9]*)$');

/// Two/three-letter codes that are safe as bare lower-case tokens.
const Set<String> _safeLowerCodes = {
  'jp', 'jpn', 'hk', 'hkg', 'tw', 'twn', 'us', 'usa', 'uk', 'gb', 'gbr',
  'kr', 'kor', 'sg', 'sgp', 'de', 'deu', 'fr', 'fra', 'au', 'aus', 'nl',
  'nld', 'br', 'bra', 'cn', 'chn', 'mo', 'mac', 'th', 'vn', 'my', 'ph',
  'ru', 'ch', 'se', 'fi', 'dk', 'pl', 'ie', 'pt', 'tr', 'ae', 'il', 'za',
  'mx', 'ar', 'cl', 'nz', 'ua', 'cz', 'hu', 'ro', 'gr', 'lu', 'ee', 'lv',
  'lt', 'bg', 'hr', 'rs', 'sk', 'si', 'md', 'kz', 'mn', 'pk', 'bd', 'lk',
  'np', 'kh', 'mm', 'bn',
};

class _CountryDefinition {
  const _CountryDefinition(
    this.group,
    this.codes,
    this.chinese,
    this.english,
  );

  final ChainCountryGroup group;

  /// ISO alpha-2/alpha-3 codes (plus `UK`) that name this group.
  final List<String> codes;
  final List<String> chinese;
  final List<String> english;
}

ChainCountryGroup _group(String key, String label, int sortOrder) =>
    ChainCountryGroup(key: key, label: '$label组', sortOrder: sortOrder);

/// Ordered by how often these exits are used; the order is the list order.
final List<_CountryDefinition> _definitions = [
  _CountryDefinition(
    _group('JP', '日本', 0),
    ['JP', 'JPN'],
    [
      '日本', '东京', '東京', 'とうきょう', '大阪', 'おおさか', '京都',
      '高知', '德岛', '徳島', '香川', '爱媛', '愛媛', '四国', '北海道',
      '神奈川', '横滨', '横浜', '名古屋', '福冈', '福岡', '札幌', '仙台',
      '神户', '神戸', '冲绳', '沖縄', '熊本', '长野', '長野', '千叶',
      '千葉', '埼玉', '广岛', '広島', '奈良', '冈山', '静冈', '静岡',
      '新潟', '宫城', '宮城', '栃木', '群马', '群馬', '茨城', '滋贺',
      '滋賀', '三重', '岐阜', '山梨', '富山', '石川', '福井', '山形',
      '秋田', '青森', '岩手', '福岛', '福島', '和歌山', '岛根', '島根',
      '鸟取', '鳥取', '山口', '佐贺', '佐賀', '长崎', '長崎', '大分',
      '宫崎', '宮崎', '鹿儿岛', '鹿児島', '关东', '关西', '九州', '本州',
    ],
    [
      'japan', 'tokyo', 'osaka', 'kyoto', 'kochi', 'tokushima', 'kagawa',
      'ehime', 'shikoku', 'hokkaido', 'kanagawa', 'yokohama', 'nagoya',
      'fukuoka', 'sapporo', 'sendai', 'kobe', 'okinawa', 'kumamoto',
      'nagano', 'chiba', 'saitama', 'hiroshima', 'nara', 'okayama',
      'shizuoka', 'niigata', 'miyagi', 'tochigi', 'gunma', 'ibaraki',
      'shiga', 'mie', 'gifu', 'yamanashi', 'toyama', 'ishikawa', 'fukui',
      'yamagata', 'akita', 'aomori', 'iwate', 'fukushima', 'wakayama',
      'shimane', 'tottori', 'yamaguchi', 'saga', 'nagasaki', 'oita',
      'miyazaki', 'kagoshima', 'kansai', 'kanto', 'kyushu', 'honshu',
    ],
  ),
  _CountryDefinition(
    _group('HK', '香港', 1),
    ['HK', 'HKG'],
    ['香港', '九龙', '九龍', '新界', '港岛', '港島'],
    ['hong kong', 'hongkong', 'kowloon'],
  ),
  _CountryDefinition(
    _group('TW', '台湾', 2),
    ['TW', 'TWN'],
    [
      '台湾', '臺灣', '台北', '臺北', '高雄', '台中', '臺中', '台南',
      '臺南', '新竹', '桃园', '桃園',
    ],
    ['taiwan', 'taipei', 'kaohsiung', 'taichung', 'tainan', 'hsinchu'],
  ),
  _CountryDefinition(
    _group('US', '美国', 3),
    ['US', 'USA'],
    [
      '美国', '美國', '纽约', '紐約', '洛杉矶', '洛杉磯', '旧金山',
      '舊金山', '三藩市', '西雅图', '西雅圖', '芝加哥', '达拉斯',
      '休斯顿', '休斯頓', '迈阿密', '邁阿密', '华盛顿', '華盛頓',
      '波士顿', '波士頓', '凤凰城', '鳳凰城', '拉斯维加斯', '圣何塞',
      '聖荷西', '硅谷', '弗吉尼亚', '俄勒冈', '德克萨斯', '加利福尼亚',
      '加州', '俄亥俄', '亚特兰大', '丹佛', '波特兰', '盐湖城', '夏威夷',
      '阿拉斯加',
    ],
    [
      'united states', 'america', 'new york', 'los angeles',
      'san francisco', 'seattle', 'chicago', 'dallas', 'houston', 'miami',
      'washington', 'boston', 'phoenix', 'las vegas', 'san jose',
      'silicon valley', 'virginia', 'oregon', 'texas', 'california',
      'ohio', 'atlanta', 'denver', 'portland', 'salt lake', 'hawaii',
      'alaska', 'ashburn', 'new jersey', 'arizona', 'florida', 'nevada',
    ],
  ),
  _CountryDefinition(
    _group('KR', '韩国', 4),
    ['KR', 'KOR'],
    ['韩国', '韓國', '首尔', '首爾', '釜山', '仁川', '大邱', '大邱'],
    ['korea', 'seoul', 'busan', 'incheon', 'daegu'],
  ),
  _CountryDefinition(
    _group('SG', '新加坡', 5),
    ['SG', 'SGP'],
    ['新加坡', '狮城', '獅城'],
    ['singapore'],
  ),
  _CountryDefinition(
    _group('GB', '英国', 6),
    ['GB', 'GBR', 'UK'],
    ['英国', '英國', '伦敦', '倫敦', '曼彻斯特', '爱丁堡', '愛丁堡'],
    [
      'united kingdom', 'britain', 'england', 'scotland', 'london',
      'manchester', 'edinburgh',
    ],
  ),
  _CountryDefinition(
    _group('DE', '德国', 7),
    ['DE', 'DEU'],
    ['德国', '德國', '柏林', '法兰克福', '法蘭克福', '慕尼黑', '汉堡', '漢堡'],
    ['germany', 'berlin', 'frankfurt', 'munich', 'hamburg'],
  ),
  _CountryDefinition(
    _group('FR', '法国', 8),
    ['FR', 'FRA'],
    ['法国', '法國', '巴黎', '马赛', '馬賽', '里昂'],
    ['france', 'paris', 'marseille', 'lyon'],
  ),
  _CountryDefinition(
    _group('CA', '加拿大', 9),
    ['CA', 'CAN'],
    ['加拿大', '多伦多', '多倫多', '温哥华', '溫哥華', '蒙特利尔', '卡尔加里', '渥太华'],
    ['canada', 'toronto', 'vancouver', 'montreal', 'calgary', 'ottawa'],
  ),
  _CountryDefinition(
    _group('AU', '澳大利亚', 10),
    ['AU', 'AUS'],
    [
      '澳大利亚', '澳大利亞', '澳洲', '悉尼', '墨尔本', '墨爾本',
      '布里斯班', '珀斯', '阿德莱德', '堪培拉',
    ],
    [
      'australia', 'sydney', 'melbourne', 'brisbane', 'perth', 'adelaide',
      'canberra',
    ],
  ),
  _CountryDefinition(
    _group('NL', '荷兰', 11),
    ['NL', 'NLD'],
    ['荷兰', '荷蘭', '阿姆斯特丹', '鹿特丹'],
    ['netherlands', 'holland', 'amsterdam', 'rotterdam'],
  ),
  _CountryDefinition(
    _group('IN', '印度', 12),
    ['IN', 'IND'],
    ['印度', '孟买', '孟買', '新德里', '班加罗尔', '金奈', '海得拉巴'],
    ['india', 'mumbai', 'delhi', 'bangalore', 'bengaluru', 'chennai', 'hyderabad'],
  ),
  _CountryDefinition(
    _group('BR', '巴西', 13),
    ['BR', 'BRA'],
    ['巴西', '圣保罗', '聖保羅', '里约', '里約'],
    ['brazil', 'sao paulo', 'são paulo', 'rio de janeiro'],
  ),
  _CountryDefinition(
    _group('CN', '中国', 14),
    ['CN', 'CHN'],
    [
      '中国', '中國', '上海', '北京', '广州', '廣州', '深圳', '成都',
      '杭州', '南京', '武汉', '武漢', '西安', '重庆', '重慶', '天津',
      '苏州', '蘇州',
    ],
    [
      'china', 'shanghai', 'beijing', 'guangzhou', 'shenzhen', 'chengdu',
      'hangzhou', 'nanjing', 'wuhan', 'xian', 'chongqing', 'tianjin',
      'suzhou',
    ],
  ),
  _CountryDefinition(
    _group('MO', '澳门', 15),
    ['MO', 'MAC'],
    ['澳门', '澳門'],
    ['macau', 'macao'],
  ),
  _CountryDefinition(
    _group('TH', '泰国', 16),
    ['TH', 'THA'],
    ['泰国', '泰國', '曼谷'],
    ['thailand', 'bangkok'],
  ),
  _CountryDefinition(
    _group('VN', '越南', 17),
    ['VN', 'VNM'],
    ['越南', '胡志明', '河内', '河內'],
    ['vietnam', 'ho chi minh', 'hanoi'],
  ),
  _CountryDefinition(
    _group('MY', '马来西亚', 18),
    ['MY', 'MYS'],
    ['马来西亚', '馬來西亞', '吉隆坡'],
    ['malaysia', 'kuala lumpur'],
  ),
  _CountryDefinition(
    _group('ID', '印度尼西亚', 19),
    ['ID', 'IDN'],
    ['印度尼西亚', '印度尼西亞', '印尼', '雅加达', '雅加達'],
    ['indonesia', 'jakarta'],
  ),
  _CountryDefinition(
    _group('PH', '菲律宾', 20),
    ['PH', 'PHL'],
    ['菲律宾', '菲律賓', '马尼拉', '馬尼拉'],
    ['philippines', 'manila'],
  ),
  _CountryDefinition(
    _group('RU', '俄罗斯', 21),
    ['RU', 'RUS'],
    ['俄罗斯', '俄羅斯', '莫斯科', '圣彼得堡'],
    ['russia', 'moscow', 'saint petersburg', 'st petersburg'],
  ),
  _CountryDefinition(
    _group('IT', '意大利', 22),
    ['IT', 'ITA'],
    ['意大利', '罗马', '羅馬', '米兰', '米蘭'],
    ['italy', 'rome', 'milan'],
  ),
  _CountryDefinition(
    _group('ES', '西班牙', 23),
    ['ES', 'ESP'],
    ['西班牙', '马德里', '馬德里', '巴塞罗那'],
    ['spain', 'madrid', 'barcelona'],
  ),
  _CountryDefinition(
    _group('CH', '瑞士', 24),
    ['CH', 'CHE'],
    ['瑞士', '苏黎世', '蘇黎世'],
    ['switzerland', 'zurich', 'zürich'],
  ),
  _CountryDefinition(
    _group('SE', '瑞典', 25),
    ['SE', 'SWE'],
    ['瑞典', '斯德哥尔摩'],
    ['sweden', 'stockholm'],
  ),
  _CountryDefinition(
    _group('NO', '挪威', 26),
    ['NO', 'NOR'],
    ['挪威', '奥斯陆', '奧斯陸'],
    ['norway', 'oslo'],
  ),
  _CountryDefinition(
    _group('FI', '芬兰', 27),
    ['FI', 'FIN'],
    ['芬兰', '芬蘭', '赫尔辛基'],
    ['finland', 'helsinki'],
  ),
  _CountryDefinition(
    _group('DK', '丹麦', 28),
    ['DK', 'DNK'],
    ['丹麦', '丹麥', '哥本哈根'],
    ['denmark', 'copenhagen'],
  ),
  _CountryDefinition(
    _group('PL', '波兰', 29),
    ['PL', 'POL'],
    ['波兰', '波蘭', '华沙', '華沙'],
    ['poland', 'warsaw'],
  ),
  _CountryDefinition(
    _group('AT', '奥地利', 30),
    ['AT', 'AUT'],
    ['奥地利', '奧地利', '维也纳', '維也納'],
    ['austria', 'vienna'],
  ),
  _CountryDefinition(
    _group('BE', '比利时', 31),
    ['BE', 'BEL'],
    ['比利时', '比利時', '布鲁塞尔'],
    ['belgium', 'brussels'],
  ),
  _CountryDefinition(
    _group('IE', '爱尔兰', 32),
    ['IE', 'IRL'],
    ['爱尔兰', '愛爾蘭', '都柏林'],
    ['ireland', 'dublin'],
  ),
  _CountryDefinition(
    _group('PT', '葡萄牙', 33),
    ['PT', 'PRT'],
    ['葡萄牙', '里斯本'],
    ['portugal', 'lisbon'],
  ),
  _CountryDefinition(
    _group('TR', '土耳其', 34),
    ['TR', 'TUR'],
    ['土耳其', '伊斯坦布尔'],
    ['turkey', 'turkiye', 'türkiye', 'istanbul'],
  ),
  _CountryDefinition(
    _group('AE', '阿联酋', 35),
    ['AE', 'ARE'],
    ['阿联酋', '阿聯酋', '迪拜'],
    ['united arab emirates', 'dubai', 'abu dhabi'],
  ),
  _CountryDefinition(
    _group('IL', '以色列', 36),
    ['IL', 'ISR'],
    ['以色列', '特拉维夫'],
    ['israel', 'tel aviv'],
  ),
  _CountryDefinition(
    _group('ZA', '南非', 37),
    ['ZA', 'ZAF'],
    ['南非', '约翰内斯堡'],
    ['south africa', 'johannesburg'],
  ),
  _CountryDefinition(
    _group('MX', '墨西哥', 38),
    ['MX', 'MEX'],
    ['墨西哥'],
    ['mexico'],
  ),
  _CountryDefinition(
    _group('AR', '阿根廷', 39),
    ['AR', 'ARG'],
    ['阿根廷', '布宜诺斯艾利斯'],
    ['argentina', 'buenos aires'],
  ),
  _CountryDefinition(
    _group('CL', '智利', 40),
    ['CL', 'CHL'],
    ['智利', '圣地亚哥', '聖地亞哥'],
    ['chile', 'santiago'],
  ),
  _CountryDefinition(
    _group('NZ', '新西兰', 41),
    ['NZ', 'NZL'],
    ['新西兰', '新西蘭', '奥克兰', '奧克蘭'],
    ['new zealand', 'auckland'],
  ),
  _CountryDefinition(
    _group('UA', '乌克兰', 42),
    ['UA', 'UKR'],
    ['乌克兰', '烏克蘭', '基辅', '基輔'],
    ['ukraine', 'kyiv', 'kiev'],
  ),
  _CountryDefinition(
    _group('CZ', '捷克', 43),
    ['CZ', 'CZE'],
    ['捷克', '布拉格'],
    ['czech', 'czechia', 'prague'],
  ),
  _CountryDefinition(
    _group('HU', '匈牙利', 44),
    ['HU', 'HUN'],
    ['匈牙利', '布达佩斯'],
    ['hungary', 'budapest'],
  ),
  _CountryDefinition(
    _group('RO', '罗马尼亚', 45),
    ['RO', 'ROU'],
    ['罗马尼亚', '羅馬尼亞', '布加勒斯特'],
    ['romania', 'bucharest'],
  ),
  _CountryDefinition(
    _group('GR', '希腊', 46),
    ['GR', 'GRC'],
    ['希腊', '希臘', '雅典'],
    ['greece', 'athens'],
  ),
  _CountryDefinition(
    _group('IS', '冰岛', 47),
    ['IS', 'ISL'],
    ['冰岛', '冰島', '雷克雅未克'],
    ['iceland', 'reykjavik'],
  ),
  _CountryDefinition(
    _group('LU', '卢森堡', 48),
    ['LU', 'LUX'],
    ['卢森堡', '盧森堡'],
    ['luxembourg'],
  ),
  _CountryDefinition(
    _group('EE', '爱沙尼亚', 49),
    ['EE', 'EST'],
    ['爱沙尼亚', '塔林'],
    ['estonia', 'tallinn'],
  ),
  _CountryDefinition(
    _group('LV', '拉脱维亚', 50),
    ['LV', 'LVA'],
    ['拉脱维亚', '里加'],
    ['latvia', 'riga'],
  ),
  _CountryDefinition(
    _group('LT', '立陶宛', 51),
    ['LT', 'LTU'],
    ['立陶宛', '维尔纽斯'],
    ['lithuania', 'vilnius'],
  ),
  _CountryDefinition(
    _group('BG', '保加利亚', 52),
    ['BG', 'BGR'],
    ['保加利亚', '索非亚'],
    ['bulgaria', 'sofia'],
  ),
  _CountryDefinition(
    _group('HR', '克罗地亚', 53),
    ['HR', 'HRV'],
    ['克罗地亚', '克羅地亞', '萨格勒布'],
    ['croatia', 'zagreb'],
  ),
  _CountryDefinition(
    _group('RS', '塞尔维亚', 54),
    ['RS', 'SRB'],
    ['塞尔维亚', '贝尔格莱德'],
    ['serbia', 'belgrade'],
  ),
  _CountryDefinition(
    _group('SK', '斯洛伐克', 55),
    ['SK', 'SVK'],
    ['斯洛伐克', '布拉迪斯拉发'],
    ['slovakia', 'bratislava'],
  ),
  _CountryDefinition(
    _group('SI', '斯洛文尼亚', 56),
    ['SI', 'SVN'],
    ['斯洛文尼亚', '卢布尔雅那'],
    ['slovenia', 'ljubljana'],
  ),
  _CountryDefinition(
    _group('MD', '摩尔多瓦', 57),
    ['MD', 'MDA'],
    ['摩尔多瓦'],
    ['moldova'],
  ),
  _CountryDefinition(
    _group('KZ', '哈萨克斯坦', 58),
    ['KZ', 'KAZ'],
    ['哈萨克斯坦', '阿拉木图'],
    ['kazakhstan', 'almaty'],
  ),
  _CountryDefinition(
    _group('MN', '蒙古', 59),
    ['MN', 'MNG'],
    ['蒙古', '乌兰巴托'],
    ['mongolia', 'ulaanbaatar'],
  ),
  _CountryDefinition(
    _group('PK', '巴基斯坦', 60),
    ['PK', 'PAK'],
    ['巴基斯坦', '卡拉奇'],
    ['pakistan', 'karachi'],
  ),
  _CountryDefinition(
    _group('BD', '孟加拉国', 61),
    ['BD', 'BGD'],
    ['孟加拉国', '孟加拉', '达卡'],
    ['bangladesh', 'dhaka'],
  ),
  _CountryDefinition(
    _group('LK', '斯里兰卡', 62),
    ['LK', 'LKA'],
    ['斯里兰卡', '科伦坡'],
    ['sri lanka', 'colombo'],
  ),
  _CountryDefinition(
    _group('NP', '尼泊尔', 63),
    ['NP', 'NPL'],
    ['尼泊尔', '加德满都'],
    ['nepal', 'kathmandu'],
  ),
  _CountryDefinition(
    _group('KH', '柬埔寨', 64),
    ['KH', 'KHM'],
    ['柬埔寨', '金边'],
    ['cambodia', 'phnom penh'],
  ),
  _CountryDefinition(
    _group('MM', '缅甸', 65),
    ['MM', 'MMR'],
    ['缅甸', '仰光'],
    ['myanmar', 'yangon'],
  ),
  _CountryDefinition(
    _group('LA', '老挝', 66),
    ['LA', 'LAO'],
    ['老挝', '万象'],
    ['laos', 'vientiane'],
  ),
  _CountryDefinition(
    _group('BN', '文莱', 67),
    ['BN', 'BRN'],
    ['文莱', '文萊'],
    ['brunei'],
  ),
];

final Map<String, ChainCountryGroup> _byCode = {
  for (final definition in _definitions)
    for (final code in definition.codes) code: definition.group,
};
