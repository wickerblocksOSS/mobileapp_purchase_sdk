part of 'domain_models.dart';

/// Exact decimal amount and untouched store-formatted price; never a double.
final class Money extends SdkValue {
  Money({
    required this.amountDecimal,
    required this.currency,
    required this.displayPrice,
  }) {
    _display(displayPrice, 'displayPrice');
    if (amountDecimal.contains(RegExp(r'\s')) ||
        !RegExp(
          r'^(0|[1-9][0-9]{0,23})(\.[0-9]{1,18})?$',
        ).hasMatch(amountDecimal)) {
      _invalid('amountDecimal');
    }
    if (currency.length != 3 || !RegExp(r'^[A-Z]{3}$').hasMatch(currency))
      _invalid('currency');
  }

  final String amountDecimal;
  final String currency;
  final String displayPrice;

  factory Money.fromJson(JsonMap json) {
    _checkKeys(json, <String>{'amountDecimal', 'currency', 'displayPrice'});
    return Money(
      amountDecimal: _string(json['amountDecimal'], 'amountDecimal'),
      currency: _string(json['currency'], 'currency'),
      displayPrice: _string(json['displayPrice'], 'displayPrice'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'amountDecimal': amountDecimal,
    'currency': currency,
    'displayPrice': displayPrice,
  };

  Money copyWith({
    String? amountDecimal,
    String? currency,
    String? displayPrice,
  }) {
    return Money(
      amountDecimal: amountDecimal ?? this.amountDecimal,
      currency: currency ?? this.currency,
      displayPrice: displayPrice ?? this.displayPrice,
    );
  }
}

final class PricingPhase extends SdkValue {
  PricingPhase({
    required this.price,
    required this.recurrence,
    this.billingPeriod,
    this.cycleCount,
  }) {
    if (billingPeriod case final value?) _id(value, 'billingPeriod');
    if (cycleCount case final value?) _quantity(value, 'cycleCount');
    if (recurrence == PricingRecurrence.finiteRecurring &&
        (billingPeriod == null || cycleCount == null)) {
      _invalid('finite pricing phase');
    }
    if (recurrence == PricingRecurrence.infiniteRecurring &&
        (billingPeriod == null || cycleCount != null)) {
      _invalid('infinite pricing phase');
    }
  }

  final Money price;
  final PricingRecurrence recurrence;
  final String? billingPeriod;
  final int? cycleCount;

  factory PricingPhase.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'price',
      'recurrence',
      'billingPeriod',
      'cycleCount',
    });
    return PricingPhase(
      price: Money.fromJson(_map(json['price'], 'price')),
      recurrence: _enum(
        json['recurrence'],
        PricingRecurrence.values,
        PricingRecurrence.unknown,
        'recurrence',
      ),
      billingPeriod: json['billingPeriod'] == null
          ? null
          : _string(json['billingPeriod'], 'billingPeriod'),
      cycleCount: json['cycleCount'] == null
          ? null
          : _integer(json['cycleCount'], 'cycleCount'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'price': price.toJson(),
    'recurrence': recurrence.name,
    'billingPeriod': billingPeriod,
    'cycleCount': cycleCount,
  };

  PricingPhase copyWith({
    Money? price,
    PricingRecurrence? recurrence,
    String? billingPeriod,
    bool clearBillingPeriod = false,
    int? cycleCount,
    bool clearCycleCount = false,
  }) {
    if (clearBillingPeriod && billingPeriod != null)
      _invalid('billingPeriod copy');
    if (clearCycleCount && cycleCount != null) _invalid('cycleCount copy');
    return PricingPhase(
      price: price ?? this.price,
      recurrence: recurrence ?? this.recurrence,
      billingPeriod: clearBillingPeriod
          ? null
          : billingPeriod ?? this.billingPeriod,
      cycleCount: clearCycleCount ? null : cycleCount ?? this.cycleCount,
    );
  }
}

/// Store-reported subscription terms; no invented expiration or renewal dates.
final class SubscriptionTerms extends SdkValue {
  SubscriptionTerms({
    this.billingPeriod,
    this.commitmentPayments,
    this.subsequentCommitmentPayments,
  }) {
    if (billingPeriod case final value?) _id(value, 'billingPeriod');
    if (commitmentPayments case final value?)
      _quantity(value, 'commitmentPayments');
    if (subsequentCommitmentPayments case final value?) {
      if (value < 0 || value > 2147483647)
        _invalid('subsequentCommitmentPayments');
    }
    if (subsequentCommitmentPayments != null && commitmentPayments == null) {
      _invalid('installment commitment');
    }
  }

  final String? billingPeriod;
  final int? commitmentPayments;
  final int? subsequentCommitmentPayments;

  factory SubscriptionTerms.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'billingPeriod',
      'commitmentPayments',
      'subsequentCommitmentPayments',
    });
    return SubscriptionTerms(
      billingPeriod: json['billingPeriod'] == null
          ? null
          : _string(json['billingPeriod'], 'billingPeriod'),
      commitmentPayments: json['commitmentPayments'] == null
          ? null
          : _integer(json['commitmentPayments'], 'commitmentPayments'),
      subsequentCommitmentPayments: json['subsequentCommitmentPayments'] == null
          ? null
          : _integer(
              json['subsequentCommitmentPayments'],
              'subsequentCommitmentPayments',
            ),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'billingPeriod': billingPeriod,
    'commitmentPayments': commitmentPayments,
    'subsequentCommitmentPayments': subsequentCommitmentPayments,
  };

  SubscriptionTerms copyWith({
    String? billingPeriod,
    bool clearBillingPeriod = false,
    int? commitmentPayments,
    bool clearCommitmentPayments = false,
    int? subsequentCommitmentPayments,
    bool clearSubsequentCommitmentPayments = false,
  }) {
    if (clearBillingPeriod && billingPeriod != null)
      _invalid('billingPeriod copy');
    if (clearCommitmentPayments && commitmentPayments != null)
      _invalid('commitmentPayments copy');
    if (clearSubsequentCommitmentPayments &&
        subsequentCommitmentPayments != null)
      _invalid('subsequentCommitmentPayments copy');
    return SubscriptionTerms(
      billingPeriod: clearBillingPeriod
          ? null
          : billingPeriod ?? this.billingPeriod,
      commitmentPayments: clearCommitmentPayments
          ? null
          : commitmentPayments ?? this.commitmentPayments,
      subsequentCommitmentPayments: clearSubsequentCommitmentPayments
          ? null
          : subsequentCommitmentPayments ?? this.subsequentCommitmentPayments,
    );
  }
}

/// Store-reported period descriptors, not an SDK-calculated expiry.
final class RentalTerms extends SdkValue {
  RentalTerms({
    this.rentalPeriod,
    this.playbackPeriod,
    this.rentalExpirationPeriod,
  }) {
    if (rentalPeriod case final value?) _id(value, 'rentalPeriod');
    if (playbackPeriod case final value?) _id(value, 'playbackPeriod');
    if (rentalExpirationPeriod case final value?) {
      _id(value, 'rentalExpirationPeriod');
      if (rentalPeriod == null) _invalid('missing rental period');
    }
    if (rentalPeriod == null && playbackPeriod == null)
      _invalid('rental terms');
  }

  final String? rentalPeriod;
  final String? playbackPeriod;

  /// Optional Play duration, retained verbatim without inferring playback or a date.
  final String? rentalExpirationPeriod;

  factory RentalTerms.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'rentalPeriod',
      'playbackPeriod',
      'rentalExpirationPeriod',
    });
    return RentalTerms(
      rentalPeriod: json['rentalPeriod'] == null
          ? null
          : _string(json['rentalPeriod'], 'rentalPeriod'),
      rentalExpirationPeriod: json['rentalExpirationPeriod'] == null
          ? null
          : _string(json['rentalExpirationPeriod'], 'rentalExpirationPeriod'),
      playbackPeriod: json['playbackPeriod'] == null
          ? null
          : _string(json['playbackPeriod'], 'playbackPeriod'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'rentalPeriod': rentalPeriod,
    'playbackPeriod': playbackPeriod,
    if (rentalExpirationPeriod != null)
      'rentalExpirationPeriod': rentalExpirationPeriod,
  };

  RentalTerms copyWith({
    String? rentalPeriod,
    bool clearRentalPeriod = false,
    String? playbackPeriod,
    bool clearPlaybackPeriod = false,
    String? rentalExpirationPeriod,
    bool clearRentalExpirationPeriod = false,
  }) {
    if (clearRentalPeriod && rentalPeriod != null)
      _invalid('rentalPeriod copy');
    if (clearRentalExpirationPeriod && rentalExpirationPeriod != null) {
      _invalid('rentalExpirationPeriod copy');
    }
    if (clearPlaybackPeriod && playbackPeriod != null)
      _invalid('playbackPeriod copy');
    return RentalTerms(
      rentalPeriod: clearRentalPeriod
          ? null
          : rentalPeriod ?? this.rentalPeriod,
      rentalExpirationPeriod: clearRentalExpirationPeriod
          ? null
          : rentalExpirationPeriod ?? this.rentalExpirationPeriod,
      playbackPeriod: clearPlaybackPeriod
          ? null
          : playbackPeriod ?? this.playbackPeriod,
    );
  }
}

/// Selection fingerprint is a nonsecret reference, not a raw store offer token.
final class CatalogOffer extends SdkValue {
  CatalogOffer({
    required this.product,
    this.offerId,
    required this.kind,
    required this.selectionFingerprint,
    required List<PricingPhase> pricingPhases,
    required this.eligibility,
    required this.observedAt,
    this.expiresAt,
    this.subscriptionTerms,
    this.rentalTerms,
    this.preorderReleaseAt,
    this.preorderPresaleEndAt,
  }) : pricingPhases = _freeze(pricingPhases) {
    if (offerId case final value?) _id(value, 'offerId');
    _id(selectionFingerprint, 'selectionFingerprint');
    _utc(observedAt, 'observedAt');
    if (expiresAt case final value?) _utc(value, 'expiresAt');
    if (pricingPhases.isEmpty) _invalid('pricingPhases');
    if (subscriptionTerms != null && rentalTerms != null) {
      _invalid('mixed offer terms');
    }
    if (subscriptionTerms != null &&
        !<ProductKind>{
          ProductKind.autoRenewing,
          ProductKind.nonRenewing,
          ProductKind.prepaid,
          ProductKind.installment,
          ProductKind.unknown,
          ProductKind.platformExtension,
        }.contains(product.kind)) {
      _invalid('subscription offer terms');
    }
    if (rentalTerms != null &&
        !<ProductKind>{
          ProductKind.rental,
          ProductKind.unknown,
          ProductKind.platformExtension,
        }.contains(product.kind)) {
      _invalid('rental offer terms');
    }
    final release = preorderReleaseAt;
    final presale = preorderPresaleEndAt;
    if (kind == OfferKind.preorder) {
      if (product.store.provider != StoreProvider.google ||
          !{
            ProductKind.consumable,
            ProductKind.nonConsumable,
          }.contains(product.kind) ||
          subscriptionTerms != null ||
          rentalTerms != null ||
          release == null ||
          presale == null ||
          release < 1 ||
          release > 9007199254740991 ||
          presale < 1 ||
          presale > release)
        _invalid('preorder terms');
    } else if (release != null || presale != null) {
      _invalid('preorder terms');
    }
    _interval(observedAt, expiresAt, 'offer expiry');
  }

  final StoreProductRef product;
  final String? offerId;
  final OfferKind kind;
  final String selectionFingerprint;
  final List<PricingPhase> pricingPhases;
  final CapabilityStatus eligibility;
  final DateTime observedAt;
  final DateTime? expiresAt;
  final SubscriptionTerms? subscriptionTerms;
  final RentalTerms? rentalTerms;

  /// Native UTC epoch milliseconds for the offer schedule, never ownership.
  final int? preorderReleaseAt, preorderPresaleEndAt;

  factory CatalogOffer.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'product',
      'offerId',
      'kind',
      'selectionFingerprint',
      'pricingPhases',
      'eligibility',
      'observedAt',
      'expiresAt',
      'subscriptionTerms',
      'rentalTerms',
      'preorderReleaseAt',
      'preorderPresaleEndAt',
    });
    return CatalogOffer(
      product: StoreProductRef.fromJson(_map(json['product'], 'product')),
      offerId: json['offerId'] == null
          ? null
          : _string(json['offerId'], 'offerId'),
      kind: _enum(json['kind'], OfferKind.values, OfferKind.unknown, 'kind'),
      selectionFingerprint: _string(
        json['selectionFingerprint'],
        'selectionFingerprint',
      ),
      pricingPhases: _list<PricingPhase>(
        json['pricingPhases'],
        'pricingPhases',
        (value) => PricingPhase.fromJson(_map(value, 'pricingPhases')),
      ),
      eligibility: _enum(
        json['eligibility'],
        CapabilityStatus.values,
        CapabilityStatus.unknown,
        'eligibility',
      ),
      observedAt: _date(json['observedAt'], 'observedAt'),
      expiresAt: json['expiresAt'] == null
          ? null
          : _date(json['expiresAt'], 'expiresAt'),
      subscriptionTerms: json['subscriptionTerms'] == null
          ? null
          : SubscriptionTerms.fromJson(
              _map(json['subscriptionTerms'], 'subscriptionTerms'),
            ),
      preorderReleaseAt: json['preorderReleaseAt'] == null
          ? null
          : _integer(json['preorderReleaseAt'], 'preorderReleaseAt'),
      preorderPresaleEndAt: json['preorderPresaleEndAt'] == null
          ? null
          : _integer(json['preorderPresaleEndAt'], 'preorderPresaleEndAt'),
      rentalTerms: json['rentalTerms'] == null
          ? null
          : RentalTerms.fromJson(_map(json['rentalTerms'], 'rentalTerms')),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'product': product.toJson(),
    'offerId': offerId,
    'kind': kind.name,
    'selectionFingerprint': selectionFingerprint,
    'pricingPhases': pricingPhases
        .map((value) => value.toJson())
        .toList(growable: false),
    'eligibility': eligibility.name,
    'observedAt': observedAt.toIso8601String(),
    'expiresAt': expiresAt?.toIso8601String(),
    'subscriptionTerms': subscriptionTerms?.toJson(),
    'rentalTerms': rentalTerms?.toJson(),
    if (preorderReleaseAt != null) 'preorderReleaseAt': preorderReleaseAt,
    if (preorderPresaleEndAt != null)
      'preorderPresaleEndAt': preorderPresaleEndAt,
  };

  CatalogOffer copyWith({
    StoreProductRef? product,
    String? offerId,
    bool clearOfferId = false,
    OfferKind? kind,
    String? selectionFingerprint,
    List<PricingPhase>? pricingPhases,
    CapabilityStatus? eligibility,
    DateTime? observedAt,
    DateTime? expiresAt,
    bool clearExpiresAt = false,
    SubscriptionTerms? subscriptionTerms,
    bool clearSubscriptionTerms = false,
    RentalTerms? rentalTerms,
    bool clearRentalTerms = false,
    int? preorderReleaseAt,
    int? preorderPresaleEndAt,
    bool clearPreorderTerms = false,
  }) {
    if (clearOfferId && offerId != null) _invalid('offerId copy');
    if (clearExpiresAt && expiresAt != null) _invalid('expiresAt copy');
    if (clearSubscriptionTerms && subscriptionTerms != null)
      _invalid('subscriptionTerms copy');
    if (clearRentalTerms && rentalTerms != null) _invalid('rentalTerms copy');
    if (clearPreorderTerms &&
        (preorderReleaseAt != null || preorderPresaleEndAt != null))
      _invalid('preorder terms copy');
    return CatalogOffer(
      product: product ?? this.product,
      offerId: clearOfferId ? null : offerId ?? this.offerId,
      kind: kind ?? this.kind,
      selectionFingerprint: selectionFingerprint ?? this.selectionFingerprint,
      pricingPhases: pricingPhases ?? this.pricingPhases,
      eligibility: eligibility ?? this.eligibility,
      observedAt: observedAt ?? this.observedAt,
      expiresAt: clearExpiresAt ? null : expiresAt ?? this.expiresAt,
      subscriptionTerms: clearSubscriptionTerms
          ? null
          : subscriptionTerms ?? this.subscriptionTerms,
      rentalTerms: clearRentalTerms ? null : rentalTerms ?? this.rentalTerms,
      preorderReleaseAt: clearPreorderTerms
          ? null
          : preorderReleaseAt ?? this.preorderReleaseAt,
      preorderPresaleEndAt: clearPreorderTerms
          ? null
          : preorderPresaleEndAt ?? this.preorderPresaleEndAt,
    );
  }
}

final class CatalogProduct extends SdkValue {
  CatalogProduct({
    required this.ref,
    required this.title,
    this.description,
    this.storefront,
    this.locale,
    this.familyShareable,
    required this.observedAt,
    required List<CatalogOffer> offers,
  }) : offers = _freeze(offers) {
    if (familyShareable != null && ref.store.provider != StoreProvider.apple)
      _invalid('family sharing metadata');
    _display(title, 'title');
    if (storefront case final value?) _id(value, 'storefront');
    if (locale case final value?) _id(value, 'locale');
    _utc(observedAt, 'observedAt');
    if (description case final text?) {
      if (text.length > 4096) _invalid('description');
    }
    for (final offer in offers) {
      if (offer.product != ref) _invalid('offer product scope');
    }
    _unique(
      offers.map((offer) => offer.selectionFingerprint),
      'offer selection',
    );
  }

  final StoreProductRef ref;
  final String title;
  final String? description;
  final String? storefront;
  final String? locale;
  final bool? familyShareable;
  final DateTime observedAt;
  final List<CatalogOffer> offers;

  factory CatalogProduct.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'ref',
      'title',
      'description',
      'storefront',
      'locale',
      'familyShareable',
      'observedAt',
      'offers',
    });
    return CatalogProduct(
      ref: StoreProductRef.fromJson(_map(json['ref'], 'ref')),
      title: _string(json['title'], 'title'),
      description: json['description'] == null
          ? null
          : _string(json['description'], 'description'),
      storefront: json['storefront'] == null
          ? null
          : _string(json['storefront'], 'storefront'),
      familyShareable: json['familyShareable'] == null
          ? null
          : _boolean(json['familyShareable'], 'familyShareable'),
      locale: json['locale'] == null ? null : _string(json['locale'], 'locale'),
      observedAt: _date(json['observedAt'], 'observedAt'),
      offers: _list<CatalogOffer>(
        json['offers'],
        'offers',
        (value) => CatalogOffer.fromJson(_map(value, 'offers')),
      ),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'ref': ref.toJson(),
    'title': title,
    'description': description,
    'storefront': storefront,
    'locale': locale,
    if (familyShareable != null) 'familyShareable': familyShareable,
    'observedAt': observedAt.toIso8601String(),
    'offers': offers.map((value) => value.toJson()).toList(growable: false),
  };

  CatalogProduct copyWith({
    StoreProductRef? ref,
    String? title,
    String? description,
    bool clearDescription = false,
    String? storefront,
    bool clearStorefront = false,
    String? locale,
    bool clearLocale = false,
    bool? familyShareable,
    bool clearFamilyShareable = false,
    DateTime? observedAt,
    List<CatalogOffer>? offers,
  }) {
    if (clearDescription && description != null) _invalid('description copy');
    if (clearStorefront && storefront != null) _invalid('storefront copy');
    if (clearLocale && locale != null) _invalid('locale copy');
    if (clearFamilyShareable && familyShareable != null)
      _invalid('family sharing copy');
    return CatalogProduct(
      ref: ref ?? this.ref,
      title: title ?? this.title,
      description: clearDescription ? null : description ?? this.description,
      storefront: clearStorefront ? null : storefront ?? this.storefront,
      locale: clearLocale ? null : locale ?? this.locale,
      familyShareable: clearFamilyShareable
          ? null
          : familyShareable ?? this.familyShareable,
      observedAt: observedAt ?? this.observedAt,
      offers: offers ?? this.offers,
    );
  }
}
