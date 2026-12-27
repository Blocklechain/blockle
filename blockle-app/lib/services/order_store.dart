// services/order_store.dart — local, on-device persistence for the order flow.
//
// Two small, independent stores, both backed by flutter_secure_storage so the
// bearer-style secrets they hold (the customer order token, the merchant admin
// token) live in the Keychain / EncryptedSharedPreferences and never in plain
// prefs or logs:
//
//   • SavedOrderStore  — the customer's placed orders (id + customerToken +
//     store slug/name) so they can reopen the live tracker later.
//   • MerchantAuthStore — the signed-in merchant's id/slug + admin token.
//
// Every read is fail-soft: a decrypt failure, a wiped keystore or a private
// window returns empty rather than throwing, so the UI always renders.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

const FlutterSecureStorage _secure = FlutterSecureStorage(
  aOptions: AndroidOptions(encryptedSharedPreferences: true),
);

// ===========================================================================
// Customer saved orders
// ===========================================================================

/// One remembered order: enough to reopen the tracker and show it in a list.
@immutable
class SavedOrder {
  final String orderId;
  final String customerToken;
  final String slug;
  final String storeName;
  final int createdAt;

  const SavedOrder({
    required this.orderId,
    required this.customerToken,
    required this.slug,
    required this.storeName,
    required this.createdAt,
  });

  Map<String, dynamic> toJson() => {
        'orderId': orderId,
        'customerToken': customerToken,
        'slug': slug,
        'storeName': storeName,
        'createdAt': createdAt,
      };

  static SavedOrder? fromJson(dynamic v) {
    if (v is! Map) return null;
    final id = (v['orderId'] ?? '').toString();
    final token = (v['customerToken'] ?? '').toString();
    if (id.isEmpty || token.isEmpty) return null;
    return SavedOrder(
      orderId: id,
      customerToken: token,
      slug: (v['slug'] ?? '').toString(),
      storeName: (v['storeName'] ?? '').toString(),
      createdAt: (v['createdAt'] is num)
          ? (v['createdAt'] as num).toInt()
          : int.tryParse('${v['createdAt']}') ?? 0,
    );
  }
}

class SavedOrderStore {
  SavedOrderStore({FlutterSecureStorage? storage}) : _s = storage ?? _secure;
  final FlutterSecureStorage _s;

  static const _key = 'bk_orders_v1';
  static const _max = 50;

  Future<List<SavedOrder>> all() async {
    try {
      final raw = await _s.read(key: _key);
      if (raw == null || raw.isEmpty) return const [];
      final list = jsonDecode(raw);
      if (list is! List) return const [];
      final out = <SavedOrder>[];
      for (final e in list) {
        final o = SavedOrder.fromJson(e);
        if (o != null) out.add(o);
      }
      // Most recent first.
      out.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      return out;
    } catch (_) {
      return const [];
    }
  }

  Future<void> add(SavedOrder order) async {
    try {
      final cur = await all();
      final next = <SavedOrder>[
        order,
        for (final o in cur)
          if (o.orderId != order.orderId) o,
      ];
      if (next.length > _max) next.removeRange(_max, next.length);
      await _s.write(key: _key, value: jsonEncode([for (final o in next) o.toJson()]));
    } catch (_) {
      // Fail-soft: not persisting a history entry must never block an order.
    }
  }

  Future<void> remove(String orderId) async {
    try {
      final cur = await all();
      final next = [for (final o in cur) if (o.orderId != orderId) o];
      await _s.write(key: _key, value: jsonEncode([for (final o in next) o.toJson()]));
    } catch (_) {/* fail-soft */}
  }
}

// ===========================================================================
// Merchant auth
// ===========================================================================

@immutable
class MerchantAuth {
  final String merchantId;
  final String token;
  final String label; // a friendly store name/slug for the header

  const MerchantAuth({
    required this.merchantId,
    required this.token,
    this.label = '',
  });

  Map<String, dynamic> toJson() =>
      {'merchantId': merchantId, 'token': token, 'label': label};

  static MerchantAuth? fromJson(dynamic v) {
    if (v is! Map) return null;
    final id = (v['merchantId'] ?? '').toString();
    final token = (v['token'] ?? '').toString();
    if (id.isEmpty || token.isEmpty) return null;
    return MerchantAuth(
      merchantId: id,
      token: token,
      label: (v['label'] ?? '').toString(),
    );
  }
}

class MerchantAuthStore {
  MerchantAuthStore({FlutterSecureStorage? storage}) : _s = storage ?? _secure;
  final FlutterSecureStorage _s;

  static const _key = 'bk_merchant_auth_v1';

  Future<MerchantAuth?> load() async {
    try {
      final raw = await _s.read(key: _key);
      if (raw == null || raw.isEmpty) return null;
      return MerchantAuth.fromJson(jsonDecode(raw));
    } catch (_) {
      return null;
    }
  }

  Future<void> save(MerchantAuth auth) async {
    try {
      await _s.write(key: _key, value: jsonEncode(auth.toJson()));
    } catch (_) {/* fail-soft */}
  }

  Future<void> clear() async {
    try {
      await _s.delete(key: _key);
    } catch (_) {/* fail-soft */}
  }
}
