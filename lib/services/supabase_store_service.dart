import 'dart:io';
import 'package:flutter/foundation.dart' hide Category;
import 'package:supabase_flutter/supabase_flutter.dart';
import '../models/category.dart';
import '../models/product.dart';
import '../models/banner_item.dart';
import '../models/order.dart';

/// Which backend the app is currently reading from.
enum DataSource { live, cached, offline, error }

/// Result of a single fetch: the parsed rows, the source, and any error.
class FetchResult<T> {
  final List<T> rows;
  final DataSource source;
  final String? error;
  const FetchResult(this.rows, this.source, {this.error});
}

class SupabaseStoreService {
  static SupabaseClient? get _client {
    try {
      return Supabase.instance.client;
    } catch (_) {
      return null;
    }
  }

  static bool get _isClientReady => _client != null;

  // ─── READ: Categories ───────────────────────────────────────────────────────

  static Future<FetchResult<Category>> fetchCategories() async {
    if (!_isClientReady) {
      return const FetchResult([], DataSource.offline, error: 'Supabase client not initialised');
    }
    try {
      final response = await _client!
          .from('categories')
          .select()
          .order('name');
      final rows = _parseRows<Category>(
        response as List<dynamic>,
        (json) => Category.fromJson(json),
        table: 'categories',
      );
      return FetchResult(rows, DataSource.live);
    } catch (e) {
      final msg = 'fetchCategories: $e';
      debugPrint('[SupabaseStore] $msg');
      return FetchResult(const [], DataSource.error, error: msg);
    }
  }

  // ─── READ: Products ──────────────────────────────────────────────────────────

  static Future<FetchResult<Product>> fetchProducts() async {
    if (!_isClientReady) {
      return const FetchResult([], DataSource.offline, error: 'Supabase client not initialised');
    }
    try {
      final response = await _client!
          .from('products')
          .select()
          .eq('is_active', true)
          .order('created_at', ascending: false);
      final rows = _parseRows<Product>(
        response as List<dynamic>,
        (json) => Product.fromJson(json),
        table: 'products',
      );
      return FetchResult(rows, DataSource.live);
    } catch (e) {
      final msg = 'fetchProducts: $e';
      debugPrint('[SupabaseStore] $msg');
      return FetchResult(const [], DataSource.error, error: msg);
    }
  }

  // ─── READ: Banners ───────────────────────────────────────────────────────────

  static Future<FetchResult<BannerItem>> fetchBanners() async {
    if (!_isClientReady) {
      return const FetchResult([], DataSource.offline, error: 'Supabase client not initialised');
    }
    try {
      final response = await _client!
          .from('banners')
          .select()
          .eq('is_active', true)
          .order('created_at', ascending: true);
      final rows = _parseRows<BannerItem>(
        response as List<dynamic>,
        (json) => BannerItem.fromJson(json),
        table: 'banners',
      );
      return FetchResult(rows, DataSource.live);
    } catch (e) {
      final msg = 'fetchBanners: $e';
      debugPrint('[SupabaseStore] $msg');
      return FetchResult(const [], DataSource.error, error: msg);
    }
  }

  // ─── WRITE: Products ─────────────────────────────────────────────────────────

  static Future<void> insertProduct(Product product) async {
    await _client!
        .from('products')
        .insert(_productToSupabaseJson(product, includeSlug: true));
  }

  static Future<void> updateProduct(Product product) async {
    await _client!
        .from('products')
        .update(_productToSupabaseJson(product, includeId: false))
        .eq('id', product.id);
  }

  static Future<void> deleteProduct(String productId) async {
    await _client!.from('products').delete().eq('id', productId);
  }

  // ─── WRITE: Categories ───────────────────────────────────────────────────────

  static Future<void> insertCategory(Category category) async {
    await _client!
        .from('categories')
        .insert(_categoryToSupabaseJson(category, includeSlug: true));
  }

  static Future<void> updateCategory(Category category) async {
    await _client!
        .from('categories')
        .update(_categoryToSupabaseJson(category, includeId: false))
        .eq('id', category.id);
  }

  static Future<void> deleteCategory(String categoryId) async {
    await _client!.from('categories').delete().eq('id', categoryId);
  }

  // ─── WRITE: Banners ──────────────────────────────────────────────────────────

  static Future<void> insertBanner(BannerItem banner) async {
    await _client!.from('banners').insert(_bannerToSupabaseJson(banner));
  }

  static Future<void> updateBanner(BannerItem banner) async {
    await _client!
        .from('banners')
        .update(_bannerToSupabaseJson(banner, includeId: false))
        .eq('id', banner.id);
  }

  static Future<void> deleteBanner(String bannerId) async {
    await _client!.from('banners').delete().eq('id', bannerId);
  }

  // ─── WRITE: Orders ───────────────────────────────────────────────────────────

  static Future<String?> insertOrder(Order order) async {
    final userId = _client?.auth.currentUser?.id;
    final data = <String, dynamic>{
      'order_number': order.id,
      'user_id': userId,
      'customer_name': order.customerName,
      'customer_email': order.customerEmail,
      'shipping_address': order.shippingAddress,
      'payment_method': order.paymentMethod,
      'applied_coupon': order.appliedCoupon,
      'subtotal': order.subtotal,
      'discount': order.discount,
      'shipping_fee': order.shippingFee,
      'tax': order.tax,
      'total': order.total,
      'status': order.status.index,
      'currency': 'NGN',
      'charged_currency': 'NGN',
      'charged_amount': order.total,
      'exchange_rate': 1.0,
    };
    if (_isUuid(order.id)) {
      data['id'] = order.id;
    }
    try {
      final inserted = await _client!
          .from('orders')
          .insert(data)
          .select('id')
          .single();
      final orderUuid = inserted['id']?.toString();
      if (orderUuid != null && order.items.isNotEmpty) {
        final itemRows = order.items
            .map((e) => {
                  'order_id': orderUuid,
                  'product_id': _isUuid(e.product.id) ? e.product.id : null,
                  'product_title': e.product.title,
                  'unit_price': e.product.price,
                  'quantity': e.quantity,
                  'selected_size': e.selectedSize,
                  'selected_color': e.selectedColor,
                  'total_price': e.totalPrice,
                })
            .toList();
        await _client!.from('order_items').insert(itemRows);
      }
      return null; // success
    } catch (e) {
      debugPrint('[SupabaseStore] insertOrder error: $e');
      return e.toString();
    }
  }

  static Future<void> updateOrderStatus(String orderId, String status) async {
    final statusCode = int.tryParse(status) ??
        OrderStatus.values
            .firstWhere(
              (e) => e.name == status,
              orElse: () => OrderStatus.processing,
            )
            .index;
    final column = _isUuid(orderId) ? 'id' : 'order_number';
    await _client!
        .from('orders')
        .update({'status': statusCode})
        .eq(column, orderId);
  }

  static Future<List<Map<String, dynamic>>> fetchAllOrders() async {
    final response = await _client!
        .from('orders')
        .select()
        .order('created_at', ascending: false);
    return List<Map<String, dynamic>>.from(response as List);
  }

  // ─── WRITE: Image Upload ─────────────────────────────────────────────────────

  /// Uploads raw image bytes (web & mobile safe) and returns the public URL.
  static Future<String?> uploadImageBytes(
    Uint8List bytes,
    String originalName,
    String bucket,
  ) async {
    try {
      final safeName = originalName.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
      final filename = 'img_${DateTime.now().millisecondsSinceEpoch}_$safeName';
      await _client!.storage.from(bucket).uploadBinary(filename, bytes);
      return _client!.storage.from(bucket).getPublicUrl(filename);
    } catch (e) {
      debugPrint('[SupabaseStore] uploadImageBytes error: $e');
      return null;
    }
  }

  /// Uploads a local file to Supabase Storage and returns the public URL.
  static Future<String?> uploadImage(String localPath, String bucket) async {
    if (kIsWeb) return null;
    try {
      final file = File(localPath);
      final filename = 'img_${DateTime.now().millisecondsSinceEpoch}_${file.uri.pathSegments.last}';
      await _client!.storage.from(bucket).upload(filename, file);
      final publicUrl = _client!.storage.from(bucket).getPublicUrl(filename);
      return publicUrl;
    } catch (e) {
      debugPrint('[SupabaseStore] uploadImage error: $e');
      return null;
    }
  }

  // ─── Helpers ────────────────────────────────────────────────────────────────

  static final RegExp _uuidRegex = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );

  static bool _isUuid(String value) => _uuidRegex.hasMatch(value.trim());

  static String _slugify(String value, {String fallbackPrefix = 'item'}) {
    final slug = value
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    if (slug.isNotEmpty) return slug;
    return '$fallbackPrefix-${DateTime.now().millisecondsSinceEpoch}';
  }

  /// Parse each row individually; skip bad rows, log the offending row + error.
  static List<T> _parseRows<T>(
    List<dynamic> raw,
    T Function(Map<String, dynamic>) fromJson, {
    required String table,
  }) {
    final result = <T>[];
    for (var i = 0; i < raw.length; i++) {
      try {
        result.add(fromJson(raw[i] as Map<String, dynamic>));
      } catch (e) {
        debugPrint(
          '[SupabaseStore] Skipping bad row $i in $table: $e\n  row: ${raw[i]}',
        );
      }
    }
    return result;
  }

  static Map<String, dynamic> _productToSupabaseJson(
    Product p, {
    bool includeId = true,
    bool includeSlug = false,
  }) {
    final map = <String, dynamic>{
      'title': p.title,
      'description': p.description,
      'category_id': _isUuid(p.categoryId) ? p.categoryId : null,
      'price': p.price,
      'original_price': p.originalPrice,
      'rating': p.rating,
      'review_count': p.reviewCount,
      'stock': p.stock,
      'images': p.images,
      'available_sizes': p.availableSizes,
      'available_colors': p.availableColors,
      'is_featured': p.isFeatured,
      'is_flash_deal': p.isFlashDeal,
      'badge': p.badge,
      'specifications': p.specifications,
      'is_active': true,
    };
    if (includeId && _isUuid(p.id)) {
      map['id'] = p.id;
    }
    if (includeSlug) {
      map['slug'] =
          '${_slugify(p.title, fallbackPrefix: 'prod')}-${DateTime.now().millisecondsSinceEpoch}';
    }
    return map;
  }

  static Map<String, dynamic> _categoryToSupabaseJson(
    Category c, {
    bool includeId = true,
    bool includeSlug = false,
  }) {
    final map = <String, dynamic>{
      'name': c.name,
      'description': c.description,
      'image_path': c.imagePath,
      'icon_code': c.iconData.codePoint,
    };
    if (includeId && _isUuid(c.id)) {
      map['id'] = c.id;
    }
    if (includeSlug) {
      map['slug'] = _slugify(c.name, fallbackPrefix: 'cat');
    }
    return map;
  }

  static Map<String, dynamic> _bannerToSupabaseJson(
    BannerItem b, {
    bool includeId = true,
  }) {
    final map = <String, dynamic>{
      'title': b.title,
      'subtitle': b.subtitle,
      'image_path': b.imagePath,
      'target_category_id':
          _isUuid(b.targetCategoryId) ? b.targetCategoryId : null,
      'badge': b.badge,
      'is_active': true,
    };
    if (includeId && _isUuid(b.id)) {
      map['id'] = b.id;
    }
    return map;
  }
}
