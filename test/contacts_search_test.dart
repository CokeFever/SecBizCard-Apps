import 'package:flutter_test/flutter_test.dart';
import 'package:secbizcard/features/contacts/presentation/screens/contacts_list_screen.dart';
import 'package:secbizcard/features/profile/domain/user_profile.dart';

void main() {
  final contact = UserProfile(
    uid: 'u1',
    displayName: '王小明',
    company: '範例科技有限公司',
    title: 'Sales Manager',
    department: '資訊安全部',
    email: 'alex.wang@example.com',
    phone: '02 2793 0303,123',
    mobile: '0912 345 678',
    address: '台北市信義區松仁路100號5樓',
    website: 'www.example.com',
    createdAt: DateTime(2026, 1, 1),
    customFields: const {
      'altName': 'Alex Wang',
      'altTitle': '業務經理',
      'fax': '02 2793 0304',
      'notes': '展覽認識',
    },
  );

  group('contactMatchesQuery', () {
    test('empty or whitespace query matches everything', () {
      expect(contactMatchesQuery(contact, ''), isTrue);
      expect(contactMatchesQuery(contact, '   '), isTrue);
    });

    test('matches primary identity fields case-insensitively', () {
      expect(contactMatchesQuery(contact, '王小明'), isTrue);
      expect(contactMatchesQuery(contact, '範例科技'), isTrue);
      expect(contactMatchesQuery(contact, 'sales manager'), isTrue);
    });

    test('matches altName and other customFields', () {
      expect(contactMatchesQuery(contact, 'alex'), isTrue);
      expect(contactMatchesQuery(contact, 'Alex Wang'), isTrue);
      expect(contactMatchesQuery(contact, '業務經理'), isTrue);
      expect(contactMatchesQuery(contact, '展覽'), isTrue);
    });

    test('matches department, email, address, website', () {
      expect(contactMatchesQuery(contact, '資訊安全部'), isTrue);
      expect(contactMatchesQuery(contact, 'alex.wang@'), isTrue);
      expect(contactMatchesQuery(contact, '松仁路'), isTrue);
      expect(contactMatchesQuery(contact, 'example.com'), isTrue);
    });

    test('matches phone/mobile/fax both formatted and digits-only', () {
      expect(contactMatchesQuery(contact, '0912 345 678'), isTrue);
      expect(contactMatchesQuery(contact, '0912345678'), isTrue);
      expect(contactMatchesQuery(contact, '0227930303'), isTrue);
      expect(contactMatchesQuery(contact, '0227930304'), isTrue);
    });

    test('returns false when query does not match any field', () {
      expect(contactMatchesQuery(contact, 'nonexistent'), isFalse);
      expect(contactMatchesQuery(contact, '0911111111'), isFalse);
    });
  });
}
