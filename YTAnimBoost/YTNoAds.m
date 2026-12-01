// YTNoAds: removes ads, sponsored content and promos from YouTube's data before it is laid out, so the ad is gone
// rather than hidden (no empty placeholder cells). Plain ObjC runtime hooks (no Substrate); built into YTAnimBoost.dylib.
//
// Ported from PoomSmart/YouTube-X Tweak.x @9a8e60a (MIT License, Copyright (c) 2022-2026 PoomSmart) and
// PoomSmart/NoYTPremium, plus the older YouTube-X hooks YouTube Plus 3.0.1 still carries under those credits
// (ads context decorators, isMonetized, promoted-video sections, elementData, paid-promotion cards).
//
// Layers, so an ad that slips past one is caught by the next:
//   1. request/response: no ad context or signals sent, ad lists in player responses are empty
//   2. data: ad sections/items/entries/Shorts removed before any cell exists
//   3. element: an ad element that still reaches rendering builds nothing (YouTube Plus 3.0.1 behaviour)
//   4. layout: a cell whose node carries an ad marker gets zero size (collapsed, no gap)
// Safety: every target is looked up by name (missing ones are skipped and listed on the diag panel), every filter
// runs in @try and falls back to YouTube's unmodified data on any exception, and YouTube's original method is always
// called outside the @try so its own errors are never swallowed.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static NSMutableArray<NSString *> *gMissing;
// shortcut: counters are not atomic (hooks can run off the main thread); they only feed the diag panel.
static unsigned gInstalled, gBlockedFeed, gBlockedReels, gBlockedElements, gBlockedLayout, gBlockedOther, gCaught;

#pragma mark - helpers

// nil-safe call of an object getter by name (YouTube's protobuf accessors are resolved lazily, so look up by name)
static id msg(id obj, NSString *name) {
    SEL sel = NSSelectorFromString(name);
    return [obj respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(obj, sel) : nil;
}
static BOOL msgBool(id obj, NSString *name) {
    SEL sel = NSSelectorFromString(name);
    return [obj respondsToSelector:sel] && ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel);
}

// Replaces an instance (or class) method; if only a superclass implements it, adds an override on this class only.
static void hook(NSString *className, BOOL classMethod, NSString *selName, IMP imp, IMP *orig) {
    Class cls = NSClassFromString(className);
    if (cls && classMethod) cls = object_getClass(cls);
    SEL sel = NSSelectorFromString(selName);
    Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
    if (!m) {
        [gMissing addObject:[NSString stringWithFormat:@"%@%@%@", className, classMethod ? @"+" : @"-", selName]];
        return;
    }
    if (orig) *orig = method_getImplementation(m); // set before the hook goes live
    if (!class_addMethod(cls, sel, imp, method_getTypeEncoding(m))) method_setImplementation(m, imp);
    gInstalled++;
}

// Logos %new equivalent for protobuf fields: install our accessor before YouTube's lazy resolver creates its own.
static void force(NSString *className, NSString *selName, IMP imp, const char *types) {
    Class cls = NSClassFromString(className);
    SEL sel = NSSelectorFromString(selName);
    if (!cls) {
        [gMissing addObject:[NSString stringWithFormat:@"%@-%@", className, selName]];
        return;
    }
    if (!class_addMethod(cls, sel, imp, types)) {
        Method m = class_getInstanceMethod(cls, sel);
        if (!m) return;
        method_setImplementation(m, imp);
    }
    gInstalled++;
}

#pragma mark - what counts as an ad

// EML template names of ad/sponsored/shopping layouts (YouTube-X list, a superset of YouTube Plus 3.0.1's).
static NSArray<NSString *> *adNames(void) {
    static NSArray<NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = @[@"brand_promo", @"brand_video_shelf", @"carousel_footered_layout", @"carousel_headered_layout",
                  @"eml.expandable_metadata", @"feed_ad_metadata", @"full_width_portrait_image_layout",
                  @"full_width_square_image_layout", @"grid_ads_image_layout", @"landscape_image_wide_button_layout",
                  @"post_shelf", @"product_carousel", @"product_engagement_panel", @"product_item", @"shopping_carousel",
                  @"shopping_item_card_list", @"statement_banner", @"square_image_layout", @"text_image_button_layout",
                  @"text_search_ad", @"video_display_full_layout", @"video_display_full_buttoned_layout"];
    });
    return names;
}
static BOOL hasAdString(NSString *description) {
    if (![description isKindOfClass:NSString.class]) return NO;
    for (NSString *name in adNames())
        if ([description containsString:name]) return YES;
    return NO;
}

static BOOL hasAdLogging(id elementRenderer) {
    return msgBool(elementRenderer, @"hasCompatibilityOptions") && msgBool(msg(elementRenderer, @"compatibilityOptions"), @"hasAdLoggingData");
}
static BOOL isAdRenderer(id elementRenderer) {
    return elementRenderer && (hasAdLogging(elementRenderer) || hasAdString([elementRenderer description]));
}

// An item of an item section: an ad element, or a promoted-video renderer.
static BOOL isAdItem(id item) {
    return isAdRenderer(msg(item, @"elementRenderer")) || msgBool(item, @"hasPromotedVideoRenderer")
        || msgBool(item, @"hasCompactPromotedVideoRenderer") || msgBool(item, @"hasPromotedVideoInlineMutedRenderer");
}
static BOOL isAdShelfItem(id item) { return isAdRenderer(msg(item, @"elementRenderer")); }

// Removes ads in place from a protobuf repeated field. Mutation errors propagate to the caller's @try.
static void removeAdItems(id array, BOOL (*isAd)(id)) {
    if (![array isKindOfClass:NSMutableArray.class]) return;
    NSIndexSet *ads = [(NSMutableArray *)array indexesOfObjectsPassingTest:^BOOL(id obj, NSUInteger idx, BOOL *stop) { return isAd(obj); }];
    if (!ads.count) return;
    [(NSMutableArray *)array removeObjectsAtIndexes:ads];
    gBlockedFeed += ads.count;
}

#pragma mark - layer 2: feed / search / watch-next sections (YouTube-X)

static NSArray *filteredSections(NSArray *array) {
    if (![array isKindOfClass:NSArray.class]) return array;
    @try {
        NSMutableArray *sections = [array mutableCopy];
        Class shelfClass = NSClassFromString(@"YTIShelfRenderer"), itemSectionClass = NSClassFromString(@"YTIItemSectionRenderer");
        NSIndexSet *remove = [sections indexesOfObjectsPassingTest:^BOOL(id section, NSUInteger idx, BOOL *stop) {
            if (shelfClass && [section isKindOfClass:shelfClass])
                removeAdItems(msg(msg(msg(section, @"content"), @"horizontalListRenderer"), @"itemsArray"), isAdShelfItem);
            if (!itemSectionClass || ![section isKindOfClass:itemSectionClass]) return NO;
            NSArray *contents = msg(section, @"contentsArray");
            if (contents.count > 1) removeAdItems(contents, isAdItem);
            return isAdItem(contents.firstObject);
        }];
        gBlockedFeed += remove.count;
        [sections removeObjectsAtIndexes:remove];
        return sections;
    } @catch (NSException *e) {
        gCaught++;
        return array;
    }
}

static void (*orig_displaySections)(id, SEL, id);
static void hook_displaySections(id self, SEL _cmd, id renderer) {
    @try {
        NSArray *sections = [self valueForKey:@"_sectionRenderers"];
        if ([sections isKindOfClass:NSArray.class]) [self setValue:[filteredSections(sections) mutableCopy] forKey:@"_sectionRenderers"];
    } @catch (NSException *e) {
        gCaught++; // ivar renamed in this YouTube version: leave the sections as they are
    }
    orig_displaySections(self, _cmd, renderer);
}

static void (*orig_addSections)(id, SEL, NSArray *);
static void hook_addSections(id self, SEL _cmd, NSArray *array) {
    orig_addSections(self, _cmd, filteredSections(array));
}

// Section-list path (YouTube Plus 3.0.1): drop sections whose first item is an ad or a promoted video.
static void (*orig_sectionListLoad)(id, SEL, id);
static void hook_sectionListLoad(id self, SEL _cmd, id model) {
    @try {
        NSMutableArray *contents = msg(model, @"contentsArray");
        if ([contents isKindOfClass:NSMutableArray.class]) {
            NSIndexSet *ads = [contents indexesOfObjectsPassingTest:^BOOL(id renderers, NSUInteger idx, BOOL *stop) {
                NSArray *items = msg(msg(renderers, @"itemSectionRenderer"), @"contentsArray");
                return isAdItem(items.firstObject);
            }];
            [contents removeObjectsAtIndexes:ads];
            gBlockedFeed += ads.count;
        }
    } @catch (NSException *e) {
        gCaught++;
    }
    orig_sectionListLoad(self, _cmd, model);
}

static BOOL isAdEntry(id entry) {
    Class supported = NSClassFromString(@"YTIItemSectionSupportedRenderers"), element = NSClassFromString(@"YTIElementRenderer");
    if (supported && [entry isKindOfClass:supported]) return isAdItem(entry);
    if (element && [entry isKindOfClass:element]) return isAdRenderer(entry);
    return NO;
}
static NSArray *filteredEntries(NSArray *entries) {
    if (![entries isKindOfClass:NSArray.class]) return entries;
    @try {
        NSIndexSet *ads = [entries indexesOfObjectsPassingTest:^BOOL(id entry, NSUInteger idx, BOOL *stop) { return isAdEntry(entry); }];
        if (!ads.count) return entries;
        NSMutableArray *filtered = [entries mutableCopy];
        [filtered removeObjectsAtIndexes:ads];
        gBlockedFeed += ads.count;
        return filtered;
    } @catch (NSException *e) {
        gCaught++;
        return entries;
    }
}
static BOOL safeIsAdEntry(id entry) {
    @try { return isAdEntry(entry); } @catch (NSException *e) { gCaught++; return NO; }
}
static id (*orig_initEntries)(id, SEL, NSArray *);
static id hook_initEntries(id self, SEL _cmd, NSArray *entries) { return orig_initEntries(self, _cmd, filteredEntries(entries)); }
static id (*orig_initTransformEntries)(id, SEL, id, NSArray *);
static id hook_initTransformEntries(id self, SEL _cmd, id transform, NSArray *entries) {
    return orig_initTransformEntries(self, _cmd, transform, filteredEntries(entries));
}
static void (*orig_insertEntries)(id, SEL, NSArray *, NSUInteger);
static void hook_insertEntries(id self, SEL _cmd, NSArray *entries, NSUInteger index) {
    NSArray *filtered = filteredEntries(entries);
    if (!entries.count || filtered.count) orig_insertEntries(self, _cmd, filtered, index); // all ads: insert nothing
}
static void (*orig_replaceEntry)(id, SEL, id, id);
static void hook_replaceEntry(id self, SEL _cmd, id oldEntry, id newEntry) {
    if (safeIsAdEntry(newEntry)) { gBlockedFeed++; return; }
    orig_replaceEntry(self, _cmd, oldEntry, newEntry);
}

// Inline feed ads arrive through externally managed ad slots after sections were filtered: reject every slot type.
static BOOL hook_isValidSlotType(id self, SEL _cmd, int type) { gBlockedOther++; return NO; }

#pragma mark - layer 3: element fallback (YouTube Plus 3.0.1 elementData)

// An ad element that reached rendering builds nothing: nil for ad-logging elements, empty data for ad layouts,
// exactly what YouTube Plus 3.0.1 returned. The description scan runs once per element object (cached).
static NSData *(*orig_elementData)(id, SEL);
static NSData *hook_elementData(id self, SEL _cmd) {
    // element -> @YES (ad layout) / @NO. Weak keys (entries vanish with the element) compared by pointer: protobuf
    // messages implement isEqual:/hash over their whole content, which is slow and would merge equal elements.
    static NSMapTable *checked;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        checked = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality
                                        valueOptions:NSPointerFunctionsStrongMemory];
    });
    @try {
        if (hasAdLogging(self)) { gBlockedElements++; return nil; }
        NSNumber *isAd;
        @synchronized(checked) { isAd = [checked objectForKey:self]; }
        if (!isAd) {
            isAd = @(hasAdString([self description]));
            @synchronized(checked) { [checked setObject:isAd forKey:self]; }
        }
        if (isAd.boolValue) { gBlockedElements++; return [NSData data]; }
    } @catch (NSException *e) {
        gCaught++;
    }
    return orig_elementData(self, _cmd);
}

#pragma mark - layer 4: layout fallback (collapse a cell whose node carries an ad marker, like YouTube Plus 3.0.1)

static BOOL nodeHasAdMarker(id node, int depth) {
    if (!node || depth > 6) return NO;
    NSString *ident = msg(node, @"accessibilityIdentifier");
    if ([ident isKindOfClass:NSString.class] && ident.length) {
        // Exact YouTube Plus / YouTube-X markers; the broad "eml.expandable_metadata" is NOT used here because the
        // normal video description panel shares that prefix.
        if ([ident isEqualToString:@"statement_banner.view"] || [ident isEqualToString:@"eml.expandable_metadata.vpp"]) return YES;
        for (NSString *name in adNames())
            if (![name isEqualToString:@"eml.expandable_metadata"] && [ident containsString:name]) return YES;
    }
    NSArray *subnodes = msg(node, @"subnodes");
    if (![subnodes isKindOfClass:NSArray.class]) return NO;
    for (id sub in subnodes)
        if (nodeHasAdMarker(sub, depth + 1)) return YES;
    return NO;
}
static CGSize (*orig_sizeForElement)(id, SEL, id);
static CGSize hook_sizeForElement(id self, SEL _cmd, id element) {
    @try {
        if (nodeHasAdMarker(msg(element, @"node"), 0)) { gBlockedLayout++; return CGSizeZero; }
    } @catch (NSException *e) {
        gCaught++;
    }
    return orig_sizeForElement(self, _cmd, element);
}

// Product ("view products") strip under videos.
static void (*orig_asDidMoveToWindow)(UIView *, SEL);
static void hook_asDidMoveToWindow(UIView *self, SEL _cmd) {
    orig_asDidMoveToWindow(self, _cmd);
    if (self.window && [self.accessibilityIdentifier isEqualToString:@"eml.expandable_metadata.vpp"]) {
        gBlockedOther++;
        [self removeFromSuperview];
    }
}

#pragma mark - Shorts ads (YouTube-X)

static BOOL isAdReel(id model) {
    @try {
        SEL videoType = NSSelectorFromString(@"videoType");
        if ([model respondsToSelector:videoType]) return ((int (*)(id, SEL))objc_msgSend)(model, videoType) == 3;
        Class nonVideo = NSClassFromString(@"YTReelNonVideoContentModel");
        if (nonVideo && [model isKindOfClass:nonVideo])
            return [[msg(msg(model, @"renderer"), @"customData") description] containsString:@"YTIReelNonVideoAdsCustomData_reelNonVideoAdsCustomData"];
    } @catch (NSException *e) {
        gCaught++;
    }
    return NO;
}
static id reelOrNil(id model) {
    if (!isAdReel(model)) return model;
    gBlockedReels++;
    return nil;
}
static id (*orig_reelDataSourceMake)(id, SEL, id);
static id hook_reelDataSourceMake(id self, SEL _cmd, id entry) { return reelOrNil(orig_reelDataSourceMake(self, _cmd, entry)); }
static id (*orig_reelModelMake)(id, SEL, id);
static id hook_reelModelMake(id self, SEL _cmd, id entry) { return reelOrNil(orig_reelModelMake(self, _cmd, entry)); }
static id (*orig_reelInfiniteMake)(id, SEL, id);
static id hook_reelInfiniteMake(id self, SEL _cmd, id entry) { return reelOrNil(orig_reelInfiniteMake(self, _cmd, entry)); }
static void (*orig_setReels)(id, SEL, NSMutableOrderedSet *);
static void hook_setReels(id self, SEL _cmd, NSMutableOrderedSet *reels) {
    @try {
        if ([reels isKindOfClass:NSMutableOrderedSet.class]) {
            NSIndexSet *ads = [reels indexesOfObjectsPassingTest:^BOOL(id obj, NSUInteger idx, BOOL *stop) { return isAdReel(obj); }];
            [reels removeObjectsAtIndexes:ads];
            gBlockedReels += ads.count;
        }
    } @catch (NSException *e) {
        gCaught++;
    }
    orig_setReels(self, _cmd, reels);
}

#pragma mark - watch page: product list, product overlay, paid-promotion cards

static BOOL isProductList(id command) {
    return [msg(msg(msg(command, @"yt_showEngagementPanelEndpoint"), @"identifier"), @"tag") isEqual:@"PAproduct_list"];
}
static void (*orig_watchNextLoad)(id, SEL, id);
static void hook_watchNextLoad(id self, SEL _cmd, id model) {
    @try {
        id onUiReady = msg(model, @"onUiReady");
        NSMutableArray *commands = msg(msg(onUiReady, @"yt_commandExecutorCommand"), @"commandsArray");
        if ([commands isKindOfClass:NSMutableArray.class]) {
            NSIndexSet *products = [commands indexesOfObjectsPassingTest:^BOOL(id c, NSUInteger idx, BOOL *stop) { return isProductList(c); }];
            [commands removeObjectsAtIndexes:products];
            gBlockedOther += products.count;
        }
        SEL setter = NSSelectorFromString(@"setOnUiReady:");
        if (isProductList(onUiReady) && [model respondsToSelector:setter]) {
            ((void (*)(id, SEL, id))objc_msgSend)(model, setter, nil);
            gBlockedOther++;
        }
    } @catch (NSException *e) {
        gCaught++;
    }
    orig_watchNextLoad(self, _cmd, model);
}

static void (*orig_insertOverlay)(id, SEL, id, id);
static void hook_insertOverlay(id self, SEL _cmd, id provider, id overlay) {
    BOOL block = NO;
    @try {
        NSString *ident = msg(overlay, @"overlayIdentifier");
        block = [ident isEqual:@"player_overlay_product_in_video"] || [ident isEqual:@"player_overlay_paid_content"];
    } @catch (NSException *e) {
        gCaught++;
    }
    if (block) { gBlockedOther++; return; }
    orig_insertOverlay(self, _cmd, provider, overlay);
}

#pragma mark - simple replacements

static id emptyArray(id self, SEL _cmd) { return [NSMutableArray array]; }
static BOOL returnNO(id self, SEL _cmd) { return NO; }
static BOOL returnNOArg(id self, SEL _cmd, id arg) { return NO; }
static BOOL returnYES(id self, SEL _cmd) { return YES; }
static id returnNil(id self, SEL _cmd) { return nil; }
static id emptyDict(id self, SEL _cmd) { return @{}; }
static id dataUtilsSignals(id self, SEL _cmd) { return @{@"ms": @""}; }
static void doNothing(id self, SEL _cmd) {}
static void ignoreArg(id self, SEL _cmd, id arg) {}

NSString *YTNoAdsStatus(void) {
    return [NSString stringWithFormat:@"hooks %u, missing %lu%@%@ | blocked feed %u shorts %u elements %u layout %u other %u | errors caught %u",
            gInstalled, (unsigned long)gMissing.count, gMissing.count ? @": " : @"", [gMissing componentsJoinedByString:@" "],
            gBlockedFeed, gBlockedReels, gBlockedElements, gBlockedLayout, gBlockedOther, gCaught];
}

__attribute__((constructor)) static void YTNoAdsInit(void) {
    gMissing = [NSMutableArray array];

    // Layer 1: video ads. Empty ad lists in every player response, not monetized, no ad signals or ads context sent.
    force(@"YTIPlayerResponse", @"playerAdsArray", (IMP)emptyArray, "@@:");
    force(@"YTIPlayerResponse", @"adSlotsArray", (IMP)emptyArray, "@@:");
    hook(@"YTIPlayerResponse", NO, @"isMonetized", (IMP)returnNO, NULL);
    force(@"YTIClientMdxGlobalConfig", @"enableSkippableAd", (IMP)returnYES, "B@:");
    hook(@"YTHotConfig", NO, @"clientInfraClientConfigIosEnableFillingEncodedHacksInnertubeContext", (IMP)returnNO, NULL);
    hook(@"YTAdShieldUtils", YES, @"spamSignalsDictionary", (IMP)emptyDict, NULL);
    hook(@"YTAdShieldUtils", YES, @"spamSignalsDictionaryWithoutIDFA", (IMP)emptyDict, NULL);
    hook(@"YTDataUtils", YES, @"spamSignalsDictionary", (IMP)dataUtilsSignals, NULL);
    hook(@"YTDataUtils", YES, @"spamSignalsDictionaryWithoutIDFA", (IMP)emptyDict, NULL);
    hook(@"YTAdsInnerTubeContextDecorator", NO, @"decorateContext:", (IMP)ignoreArg, NULL);
    hook(@"YTAccountScopedAdsInnerTubeContextDecorator", NO, @"decorateContext:", (IMP)ignoreArg, NULL);
    hook(@"YTLocalPlaybackController", NO, @"createAdsPlaybackCoordinator", (IMP)returnNil, NULL);
    hook(@"MDXSession", NO, @"adPlaying:", (IMP)ignoreArg, NULL);
    hook(@"MDXSessionImpl", NO, @"adPlaying:", (IMP)ignoreArg, NULL);

    // Layer 2: feed, search and watch-next (suggested videos). Remove ad/sponsored sections, items and entries.
    hook(@"YTInnerTubeCollectionViewController", NO, @"displaySectionsWithReloadingSectionControllerByRenderer:", (IMP)hook_displaySections, (IMP *)&orig_displaySections);
    hook(@"YTInnerTubeCollectionViewController", NO, @"addSectionsFromArray:", (IMP)hook_addSections, (IMP *)&orig_addSections);
    hook(@"YTSectionListViewController", NO, @"loadWithModel:", (IMP)hook_sectionListLoad, (IMP *)&orig_sectionListLoad);
    hook(@"YTArraySectionViewModel", NO, @"initWithEntries:", (IMP)hook_initEntries, (IMP *)&orig_initEntries);
    hook(@"YTArraySectionViewModel", NO, @"initWithTransform:entries:", (IMP)hook_initTransformEntries, (IMP *)&orig_initTransformEntries);
    hook(@"YTArraySectionViewModel", NO, @"insertEntries:atIndex:", (IMP)hook_insertEntries, (IMP *)&orig_insertEntries);
    hook(@"YTArraySectionViewModel", NO, @"replaceEntry:withEntry:", (IMP)hook_replaceEntry, (IMP *)&orig_replaceEntry);
    hook(@"YTAdElementsCellExternallyManagedSlotAdapterImpl", NO, @"isValidSlotType:", (IMP)hook_isValidSlotType, NULL);

    // Shorts ads.
    hook(@"YTReelDataSource", NO, @"makeContentModelForEntry:", (IMP)hook_reelDataSourceMake, (IMP *)&orig_reelDataSourceMake);
    hook(@"YTReelContentModel", YES, @"makeContentModelForEntry:", (IMP)hook_reelModelMake, (IMP *)&orig_reelModelMake);
    hook(@"YTReelInfinitePlaybackDataSource", NO, @"makeContentModelForEntry:", (IMP)hook_reelInfiniteMake, (IMP *)&orig_reelInfiniteMake);
    hook(@"YTReelInfinitePlaybackDataSource", NO, @"setReels:", (IMP)hook_setReels, (IMP *)&orig_setReels);

    // Watch page: product list panel, in-video product overlay, paid-promotion cards.
    hook(@"YTWatchNextResponseViewController", NO, @"loadWithModel:", (IMP)hook_watchNextLoad, (IMP *)&orig_watchNextLoad);
    hook(@"YTMainAppVideoPlayerOverlayViewController", NO, @"playerOverlayProvider:didInsertPlayerOverlay:", (IMP)hook_insertOverlay, (IMP *)&orig_insertOverlay);
    hook(@"YTMainAppVideoPlayerOverlayViewController", NO, @"setPaidContentWithPlayerData:", (IMP)ignoreArg, NULL);
    hook(@"YTInlineMutedPlaybackPlayerOverlayViewController", NO, @"setPaidContentWithPlayerData:", (IMP)ignoreArg, NULL);

    // Promos and premium upsell pop-ups (NoYTPremium).
    hook(@"YTCommerceEventGroupHandler", NO, @"addEventHandlers", (IMP)doNothing, NULL);
    hook(@"YTInterstitialPromoEventGroupHandler", NO, @"addEventHandlers", (IMP)doNothing, NULL);
    hook(@"YTPromosheetEventGroupHandler", NO, @"addEventHandlers", (IMP)doNothing, NULL);
    hook(@"YTPromoThrottleController", NO, @"canShowThrottledPromo", (IMP)returnNO, NULL);
    hook(@"YTPromoThrottleController", NO, @"canShowThrottledPromoWithFrequencyCap:", (IMP)returnNOArg, NULL);
    hook(@"YTPromoThrottleController", NO, @"canShowThrottledPromoWithFrequencyCaps:", (IMP)returnNOArg, NULL);
    hook(@"YTIShowFullscreenInterstitialCommand", NO, @"shouldThrottleInterstitial", (IMP)returnYES, NULL);

    // Layers 3 and 4: fallbacks for anything that slipped past the data filters.
    hook(@"YTIElementRenderer", NO, @"elementData", (IMP)hook_elementData, (IMP *)&orig_elementData);
    hook(@"ASCollectionView", NO, @"sizeForElement:", (IMP)hook_sizeForElement, (IMP *)&orig_sizeForElement);
    hook(@"_ASDisplayView", NO, @"didMoveToWindow", (IMP)hook_asDidMoveToWindow, (IMP *)&orig_asDidMoveToWindow);
}
