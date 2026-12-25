#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <errno.h>
#import <fcntl.h>
#import <stdint.h>
#import <string.h>
#import <unistd.h>

#import "nPlayerPrivate.h"

typedef void (*MSHookMessageEx_t)(Class cls, SEL sel, IMP imp, IMP *result);

static MSHookMessageEx_t ResolveMSHookMessageEx(void) {
    return (MSHookMessageEx_t)dlsym(RTLD_DEFAULT, "MSHookMessageEx");
}

static NSString *const kPrefKey = @"SubtitleRefreshRate";

static NSString *NPLocalized(NSString *key, NSString *fallback) {
    return [[NSBundle mainBundle] localizedStringForKey:key value:fallback table:nil];
}

static NSString *NPLanguageCode(void) {
    NSString *code = [NSBundle mainBundle].preferredLocalizations.firstObject;
    if (!code) {
        return @"en";
    }
    return code;
}

static NSString *NPTitleSubtitleRefreshRate(void) {
    static NSDictionary<NSString *, NSString *> *table = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = @{
            @"en": @"Subtitle Refresh Rate",
            @"zh-Hans": @"字幕刷新率",
            @"zh-Hant": @"字幕更新率",
            @"ja": @"字幕更新頻度",
            @"ko": @"자막 갱신 빈도",
            @"de": @"Untertitel-Aktualisierungsrate",
            @"fr": @"Fréquence de rafraîchissement des sous-titres",
            @"es": @"Frecuencia de actualización de subtítulos",
            @"ru": @"Частота обновления субтитров",
            @"ar": @"معدل تحديث الترجمة النصية",
        };
    });
    NSString *value = table[NPLanguageCode()];
    return value ?: table[@"en"];
}

static NSInteger ScreenMaxFPS(void) {
    static NSInteger cached = 0;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSInteger fps = 60;
        if (@available(iOS 10.0, *)) {
            NSInteger v = (NSInteger)UIScreen.mainScreen.maximumFramesPerSecond;
            if (v > 0) {
                fps = v;
            }
        }
        cached = fps;
    });
    return cached;
}

static NSInteger ConfiguredRefreshRate(void) {
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:kPrefKey];
    if ([v respondsToSelector:@selector(integerValue)]) {
        NSInteger n = [v integerValue];
        if (n > 0) {
            return n;
        }
    }
    return 0;
}

static NSArray<NSNumber *> *AvailableRefreshRates(void) {
    NSInteger base = ScreenMaxFPS();
    NSMutableArray<NSNumber *> *out = [NSMutableArray array];
    for (NSNumber *n in @[@15, @24, @30, @50, @60, @90, @120]) {
        NSInteger v = n.integerValue;
        if (v <= base && base % v == 0) {
            [out addObject:n];
        }
    }
    return out;
}

static NSString *RefreshRateDetail(void) {
    NSInteger fps = ConfiguredRefreshRate();
    if (fps <= 0) {
        return NPLocalized(@"Default", @"Default");
    }
    return [NSString stringWithFormat:@"%ld Hz", (long)fps];
}

static void PushRefreshRatePage(id host) {
    UINavigationController *navigationController = [host navigationController];
    Class controllerClass = objc_getClass("GlobalSettingsBaseController");
    if (!navigationController || !controllerClass || !class_getInstanceMethod(controllerClass, @selector(initWithItems:))) {
        return;
    }

    __weak id weakHost = host;
    NSMutableArray<NSNumber *> *values = [NSMutableArray arrayWithObject:@0];
    [values addObjectsFromArray:AvailableRefreshRates()];

    NSMutableArray<NSDictionary *> *items = [NSMutableArray arrayWithCapacity:values.count];
    for (NSNumber *value in values) {
        NSInteger fps = value.integerValue;
        NSMutableDictionary *row = [NSMutableDictionary dictionary];
        row[@"Title"] = fps > 0 ? [NSString stringWithFormat:@"%ld Hz", (long)fps]
                                : NPLocalized(@"Default", @"Default");
        row[@"CellHandler"] = ^(UITableView *tableView, UITableViewCell *cell) {
            cell.accessoryType = ConfiguredRefreshRate() == fps ? UITableViewCellAccessoryCheckmark
                                                               : UITableViewCellAccessoryNone;
        };
        row[@"SelectionHandler"] = ^(UITableView *tableView, NSDictionary *item) {
            NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
            if (fps > 0) {
                [defaults setInteger:fps forKey:kPrefKey];
            } else {
                [defaults removeObjectForKey:kPrefKey];
            }
            [defaults synchronize];
            [[weakHost navigationController] popViewControllerAnimated:YES];
        };
        [items addObject:row];
    }

    GlobalSettingsBaseController *page = [[controllerClass alloc] initWithItems:items];
    page.title = NPTitleSubtitleRefreshRate();
    [navigationController pushViewController:page animated:YES];
}

static void (*orig_setFrameInterval)(id, SEL, NSInteger);

static void hook_setFrameInterval(id self, SEL _cmd, NSInteger interval) {
    if (interval == 4) {
        NSInteger fps = ConfiguredRefreshRate();
        if (fps > 0) {
            NSInteger base = ScreenMaxFPS();
            NSInteger divisor = (base + fps / 2) / fps;
            if (divisor < 1) {
                divisor = 1;
            }
            interval = divisor;
        }
    }
    if (orig_setFrameInterval) {
        orig_setFrameInterval(self, _cmd, interval);
    }
}

/* ---- Post Processing: scaling kernel ------------------------------------
 *
 * The bridge observes preference changes to hot-reload its Metal pipeline and
 * TriggerPostProcessingRedraw schedules an immediate redraw even while paused. */

static NSString *const kScaleKernelPrefKey = @"PPVideoScaleKernel";
static NSString *const kScaleKernelUpPrefKey = @"PPVideoScaleKernelUpscale";
static NSString *const kAntiRingingDownPrefKey = @"PPVideoAntiRinging";
static NSString *const kAntiRingingUpPrefKey = @"PPVideoAntiRingingUpscale";
static NSString *const kAntiAliasingPrefKey = @"PPVideoAntiAliasing";
static NSString *const kDebandingPrefKey = @"PPVideoDebanding";

/* The app adds a private UISwitch helper; it is not in the SDK. */
@interface UIControl (nPlayerEnhance)
- (void)addActionHandler:(void (^)(id sender))handler forControlEvents:(UIControlEvents)events;
@end

/* BOOL-returning getter reached through respondsToSelector:. */
@protocol NPScaleKernelPlayer
- (BOOL)videoPostProcessingEnabled;
@end

/* The menu rows only mean something when the bridge that reads these
 * preferences is loaded. Its export exists only in that dylib, so a missing or
 * failed load hides the rows instead of leaving settings that change nothing. */
static BOOL ScaleKernelBridgeLoaded(void) {
    static BOOL loaded = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        loaded = dlsym(RTLD_DEFAULT, "npa_renderer_pp_hdr_shader_source") != NULL;
    });
    return loaded;
}

static NSInteger ConfiguredKernel(NSString *key) {
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:key];
    return [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : 0;
}

static NSInteger ConfiguredScaleKernel(void) {
    return ConfiguredKernel(kScaleKernelPrefKey);
}

static NSString *ScaleKernelName(NSInteger kernel) {
    switch (kernel) {
        case 1: return @"Catmull-Rom";
        case 2: return @"Mitchell";
        case 3: return @"Bicubic A=-0.75";
        case 4: return @"Lanczos2";
        case 5: return @"Lanczos3";
        case 6: return @"B-Spline";
        case 7: return @"Spline36";
        case 8: return @"Spline64";
        default: return NPLocalized(@"Default", @"Default");
    }
}

static NSString *NPTitleScaleKernel(void) {
    static NSDictionary<NSString *, NSString *> *table = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = @{
            @"en": @"Downscaling Kernel",
            @"zh-Hans": @"缩小算法",
            @"zh-Hant": @"縮小演算法",
            @"ja": @"ダウンスケーリング",
            @"ko": @"다운스케일링 커널",
            @"de": @"Herunterskalierung",
            @"fr": @"Noyau de réduction",
            @"es": @"Kernel de reducción",
            @"ru": @"Ядро уменьшения",
            @"ar": @"نواة التصغير",
        };
    });
    NSString *value = table[NPLanguageCode()];
    return value ?: table[@"en"];
}

static NSString *NPTitleScaleKernelUp(void) {
    static NSDictionary<NSString *, NSString *> *table = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = @{
            @"en": @"Upscaling Kernel",
            @"zh-Hans": @"放大算法",
            @"zh-Hant": @"放大演算法",
            @"ja": @"アップスケーリング",
            @"ko": @"업스케일링 커널",
            @"de": @"Hochskalierungskernel",
            @"fr": @"Noyau d'agrandissement",
            @"es": @"Kernel de escalado",
            @"ru": @"Ядро увеличения",
            @"ar": @"نواة التكبير",
        };
    });
    NSString *value = table[NPLanguageCode()];
    return value ?: table[@"en"];
}

static NSString *NPTitleAntiRingingDown(void) {
    static NSDictionary<NSString *, NSString *> *table = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = @{
            @"en": @"Anti-Ringing (Downscaling)",
            @"zh-Hans": @"抗振铃（缩小）",
            @"zh-Hant": @"抗振鈴（縮小）",
            @"ja": @"リンギング抑制（縮小）",
            @"ko": @"링잉 억제 (축소)",
            @"de": @"Ringartefakte (Verkleinern)",
            @"fr": @"Anti-résonance (réduction)",
            @"es": @"Antirretumbo (reducción)",
            @"ru": @"Подавление звона (уменьшение)",
            @"ar": @"منع الرنين (تصغير)",
        };
    });
    NSString *value = table[NPLanguageCode()];
    return value ?: table[@"en"];
}

static NSString *NPTitleAntiRingingUp(void) {
    static NSDictionary<NSString *, NSString *> *table = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = @{
            @"en": @"Anti-Ringing (Upscaling)",
            @"zh-Hans": @"抗振铃（放大）",
            @"zh-Hant": @"抗振鈴（放大）",
            @"ja": @"リンギング抑制（拡大）",
            @"ko": @"링잉 억제 (확대)",
            @"de": @"Ringartefakte (Vergrößern)",
            @"fr": @"Anti-résonance (agrandissement)",
            @"es": @"Antirretumbo (escalado)",
            @"ru": @"Подавление звона (увеличение)",
            @"ar": @"منع الرنين (تكبير)",
        };
    });
    NSString *value = table[NPLanguageCode()];
    return value ?: table[@"en"];
}

static NSString *NPTitleDebanding(void) {
    static NSDictionary<NSString *, NSString *> *table = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = @{
            @"en": @"Debanding",
            @"zh-Hans": @"去色带",
            @"zh-Hant": @"去色帶",
            @"ja": @"バンディング軽減",
            @"ko": @"밴딩 제거",
            @"de": @"Banding reduzieren",
            @"fr": @"Réduction des bandes",
            @"es": @"Reducción de bandas",
            @"ru": @"Устранение полос",
            @"ar": @"إزالة التدرجات اللونية المتقطعة",
        };
    });
    return table[NPLanguageCode()] ?: table[@"en"];
}

static NSString *NPTitleAntiAliasing(void) {
    static NSDictionary<NSString *, NSString *> *table = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = @{
            @"en": @"Anti-Aliasing",
            @"zh-Hans": @"抗锯齿",
            @"zh-Hant": @"抗鋸齒",
            @"ja": @"アンチエイリアス",
            @"ko": @"안티 앨리어싱",
            @"de": @"Kantenglättung",
            @"fr": @"Anti-crénelage",
            @"es": @"Suavizado de bordes",
            @"ru": @"Сглаживание",
            @"ar": @"إزالة التسنن",
        };
    });
    NSString *value = table[NPLanguageCode()];
    return value ?: table[@"en"];
}

/* Three levels rather than a switch, because the choice is a trade-off. The
 * names are ours: the app's own string table has no word for these. */
static NSString *AntiAliasingName(NSInteger level) {
    static NSDictionary<NSString *, NSArray<NSString *> *> *table = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = @{
            @"en": @[@"Off", @"Balance", @"Quality"],
            @"zh-Hans": @[@"关", @"平衡", @"质量"],
            @"zh-Hant": @[@"關", @"平衡", @"品質"],
            @"ja": @[@"オフ", @"バランス", @"高画質"],
            @"ko": @[@"끔", @"균형", @"고품질"],
            @"de": @[@"Aus", @"Ausgewogen", @"Qualität"],
            @"fr": @[@"Désactivé", @"Équilibré", @"Qualité"],
            @"es": @[@"Desactivado", @"Equilibrado", @"Calidad"],
            @"ru": @[@"Выкл.", @"Баланс", @"Качество"],
            @"ar": @[@"إيقاف", @"متوازن", @"جودة"],
        };
    });
    NSArray<NSString *> *names = table[NPLanguageCode()] ?: table[@"en"];
    if (level < 0 || level >= (NSInteger)[names count]) {
        level = 0;
    }
    return names[(NSUInteger)level];
}

/* Re-applies the current in-memory brightness on the underlying player view
 * (bypassing MediaPlayerController's config persistence) so the renderer marks
 * a frame ready for redraw even while paused. */
static void TriggerPostProcessingRedraw(id settingController) {
    if (!settingController || ![settingController respondsToSelector:@selector(mediaPlayer)]) {
        return;
    }
    id controller = ((id (*)(id, SEL))objc_msgSend)(settingController, @selector(mediaPlayer));
    if (!controller) {
        return;
    }
    Ivar ivar = class_getInstanceVariable(object_getClass(controller), "_mediaPlayer");
    if (!ivar) {
        return;
    }
    id playerView = object_getIvar(controller, ivar);
    if (!playerView
        || ![playerView respondsToSelector:@selector(colorBrightness)]
        || ![playerView respondsToSelector:@selector(setColorBrightness:)]) {
        return;
    }
    float brightness = ((float (*)(id, SEL))objc_msgSend)(playerView, @selector(colorBrightness));
    ((void (*)(id, SEL, float))objc_msgSend)(playerView, @selector(setColorBrightness:), brightness);
}

/* The app's own single-choice sub-pages (Color Space, Deinterlacing) use plain
 * SettingsBaseController: alloc/init + setItems: + setTitle:. That class has no
 * grouped section header band, which is why they show no blank strip on top.
 *
 * `names` is indexed by the stored value, so one page builder serves both the
 * kernel lists and the three anti-aliasing levels. */
static void PushChoicePage(id host, NSString *key, NSString *title,
                           NSArray<NSString *> *names) {
    UINavigationController *navigationController = [host navigationController];
    Class controllerClass = objc_getClass("SettingsBaseController");
    if (!navigationController || !controllerClass
        || !class_getInstanceMethod(controllerClass, @selector(setItems:))) {
        return;
    }

    __weak id weakHost = host;
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    for (NSInteger choice = 0; choice < (NSInteger)[names count]; choice++) {
        NSMutableDictionary *row = [NSMutableDictionary dictionary];
        row[@"Title"] = names[(NSUInteger)choice];
        row[@"CellHandler"] = ^(UITableView *tableView, UITableViewCell *cell) {
            cell.accessoryType = ConfiguredKernel(key) == choice ? UITableViewCellAccessoryCheckmark
                                                                : UITableViewCellAccessoryNone;
        };
        row[@"SelectionHandler"] = ^(UITableView *tableView, NSDictionary *item) {
            NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
            if (choice > 0) {
                [defaults setInteger:choice forKey:key];
            } else {
                [defaults removeObjectForKey:key];
            }
            [defaults synchronize];
            TriggerPostProcessingRedraw(weakHost);
            [[weakHost navigationController] popViewControllerAnimated:YES];
        };
        [items addObject:row];
    }

    id page = ((id (*)(id, SEL))objc_msgSend)(
        ((id (*)(id, SEL))objc_msgSend)(controllerClass, @selector(alloc)), @selector(init));
    if (!page) {
        return;
    }
    ((void (*)(id, SEL, id))objc_msgSend)(page, @selector(setItems:), items);
    ((void (*)(id, SEL, id))objc_msgSend)(page, @selector(setTitle:), title);
    [navigationController pushViewController:page animated:YES];
}

static NSArray<NSString *> *ScaleKernelNames(void) {
    static NSArray<NSString *> *names = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray<NSString *> *list = [NSMutableArray array];
        for (NSInteger kernel = 0; kernel <= 8; kernel++) {
            [list addObject:ScaleKernelName(kernel)];
        }
        names = [list copy];
    });
    return names;
}

static void PushScaleKernelPage(id host, NSString *key, NSString *title) {
    PushChoicePage(host, key, title, ScaleKernelNames());
}

static void (*orig_ppRefresh)(id, SEL);

/* The page rebuilds its item list on init, on setMediaPlayer: and on every
 * toggle, and it only builds its six dependent rows while Post Processing is
 * on. Appending here inherits that exact gating: with PP off the page has one
 * row and ours are absent, which is the app's own convention rather than
 * disabled rows of our own invention. */
static void hook_ppRefresh(id self, SEL _cmd) {
    if (orig_ppRefresh) {
        orig_ppRefresh(self, _cmd);
    }
    if (!ScaleKernelBridgeLoaded()) {
        return;
    }
    /* The page's own rows are gated on this flag; ours have to match, or the
     * settings stay visible while nothing can consume them. */
    if (![self respondsToSelector:@selector(mediaPlayer)]) {
        return;
    }
    id player = [self performSelector:@selector(mediaPlayer)];
    if (!player || ![player respondsToSelector:@selector(videoPostProcessingEnabled)]) {
        return;
    }
    if (![(id<NPScaleKernelPlayer>)player videoPostProcessingEnabled]) {
        return;
    }
    if (![self respondsToSelector:@selector(items)]
        || ![self respondsToSelector:@selector(setItems:)]) {
        return;
    }
    id current = [self performSelector:@selector(items)];
    if (![current isKindOfClass:[NSArray class]]) {
        return;
    }

    __weak id weakSelf = self;
    NSMutableArray *items = [current mutableCopy];

    NSMutableDictionary *down = [NSMutableDictionary dictionary];
    down[@"Title"] = NPTitleScaleKernel();
    down[@"AccessoryType"] = @1;
    down[@"CellHandler"] = ^(UITableView *tableView, UITableViewCell *cell) {
        cell.detailTextLabel.text = ScaleKernelName(ConfiguredScaleKernel());
    };
    down[@"SelectionHandler"] = ^(UITableView *tableView, NSDictionary *item) {
        PushScaleKernelPage(weakSelf, kScaleKernelPrefKey, NPTitleScaleKernel());
    };
    [items addObject:down];

    /* The upscaling choice falls back to the downscaling one, so an unset key
     * shows what the bridge will actually use. */
    NSMutableDictionary *up = [NSMutableDictionary dictionary];
    up[@"Title"] = NPTitleScaleKernelUp();
    up[@"AccessoryType"] = @1;
    up[@"CellHandler"] = ^(UITableView *tableView, UITableViewCell *cell) {
        NSInteger chosen = ConfiguredKernel(kScaleKernelUpPrefKey);
        cell.detailTextLabel.text = ScaleKernelName(chosen ? chosen : ConfiguredScaleKernel());
    };
    up[@"SelectionHandler"] = ^(UITableView *tableView, NSDictionary *item) {
        PushScaleKernelPage(weakSelf, kScaleKernelUpPrefKey, NPTitleScaleKernelUp());
    };
    [items addObject:up];

    /* Same shape the app uses for its own switch row: build the UISwitch in
     * the cell handler, attach it as the accessory, and turn selection off.
     * Debanding shares the same preference-backed switch behavior. */
    NSArray<NSString *> *ringTitles = @[NPTitleAntiRingingDown(), NPTitleAntiRingingUp(), NPTitleDebanding()];
    NSArray<NSString *> *ringKeyList = @[kAntiRingingDownPrefKey, kAntiRingingUpPrefKey, kDebandingPrefKey];
    for (NSUInteger side = 0; side < ringTitles.count; side++) {
        NSString *key = ringKeyList[side];
        NSMutableDictionary *ring = [NSMutableDictionary dictionary];
        ring[@"Title"] = ringTitles[side];
        ring[@"CellHandler"] = ^(UITableView *tableView, UITableViewCell *cell) {
            UISwitch *toggle = [[UISwitch alloc] initWithFrame:CGRectZero];
            toggle.on = ConfiguredKernel(key) != 0;
            [toggle addActionHandler:^(UISwitch *sender) {
                NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
                if (sender.isOn) {
                    [defaults setInteger:1 forKey:key];
                } else {
                    [defaults removeObjectForKey:key];
                }
                [defaults synchronize];
                TriggerPostProcessingRedraw(weakSelf);
            } forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        };
        [items addObject:ring];
    }

    NSMutableDictionary *aa = [NSMutableDictionary dictionary];
    aa[@"Title"] = NPTitleAntiAliasing();
    aa[@"AccessoryType"] = @1;
    aa[@"CellHandler"] = ^(UITableView *tableView, UITableViewCell *cell) {
        cell.detailTextLabel.text = AntiAliasingName(ConfiguredKernel(kAntiAliasingPrefKey));
    };
    aa[@"SelectionHandler"] = ^(UITableView *tableView, NSDictionary *item) {
        NSMutableArray<NSString *> *levels = [NSMutableArray array];
        for (NSInteger level = 0; level <= 2; level++) {
            [levels addObject:AntiAliasingName(level)];
        }
        PushChoicePage(weakSelf, kAntiAliasingPrefKey, NPTitleAntiAliasing(), levels);
    };
    [items addObject:aa];

    ((void (*)(id, SEL, id))objc_msgSend)(self, @selector(setItems:), items);
}

static id (*orig_initWithSections)(id, SEL, id);

static id hook_initWithSections(id self, SEL _cmd, id sections) {
    BOOL isSubtitlePage = NO;
    if ([sections isKindOfClass:[NSMutableArray class]] && [sections count] > 0) {
        for (NSUInteger i = 0; i < [sections count]; i++) {
            id section = [sections objectAtIndex:i];
            if (![section isKindOfClass:[NSDictionary class]]) {
                continue;
            }
            id title = section[@"Title"];
            if ([title isKindOfClass:[NSString class]] && [title isEqualToString:@"SSA/ASS"]) {
                isSubtitlePage = YES;
                break;
            }
        }
        if (isSubtitlePage && [[sections objectAtIndex:0] isKindOfClass:[NSDictionary class]]) {
            NSMutableDictionary *topSection = [[sections objectAtIndex:0] mutableCopy];
            id rawItems = topSection[@"Items"];
            if ([rawItems isKindOfClass:[NSArray class]]) {
                __weak id weakSelf = self;
                NSMutableDictionary *row = [NSMutableDictionary dictionary];
                row[@"Title"] = NPTitleSubtitleRefreshRate();
                row[@"AccessoryType"] = @1;
                row[@"CellHandler"] = ^(UITableView *tableView, UITableViewCell *cell) {
                    cell.detailTextLabel.text = RefreshRateDetail();
                };
                row[@"SelectionHandler"] = ^(UITableView *tableView, NSDictionary *item) {
                    PushRefreshRatePage(weakSelf);
                };

                NSMutableArray *items = [rawItems mutableCopy];
                [items addObject:row];
                topSection[@"Items"] = items;
                [sections replaceObjectAtIndex:0 withObject:topSection];
            }
        }
    }
    if (orig_initWithSections) {
        return orig_initWithSections(self, _cmd, sections);
    }
    return self;
}

static NSString *KVOKeyForPlayerConfigKey(NSString *key) {
    static NSDictionary<NSString *, NSString *> *table = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = @{
            @"ShowSubtitles": @"showSubtitles",
            @"TextToSpeechEnabled": @"textToSpeechEnabled",
            @"TextToSpeechSpeakingRate": @"textToSpeechSpeakingRate",
            @"TextToSpeechLanguage": @"textToSpeechLanguage",
        };
    });
    return table[key];
}

static void (*orig_setObjectForKey)(id, SEL, id, id);

static void hook_setObjectForKey(id self, SEL _cmd, id object, id key) {
    NSString *kvoKey = nil;
    if ([key isKindOfClass:[NSString class]]) {
        kvoKey = KVOKeyForPlayerConfigKey(key);
    }
    if (kvoKey) {
        [self willChangeValueForKey:kvoKey];
    }
    if (orig_setObjectForKey) {
        orig_setObjectForKey(self, _cmd, object, key);
    }
    if (kvoKey) {
        [self didChangeValueForKey:kvoKey];
    }
}

static const void *kSubtitleRefreshPendingKey = &kSubtitleRefreshPendingKey;

static BOOL ControllerShowsSubtitles(id controller) {
    if (![controller respondsToSelector:@selector(showSubtitles)]) {
        return NO;
    }
    return [(MediaPlayerController *)controller showSubtitles];
}

static void ForceSubtitleRefresh(id controller) {
    if ([controller respondsToSelector:@selector(updateSubtitles)]) {
        [(MediaPlayerController *)controller updateSubtitles];
    }

    Ivar subtitlesIvar = class_getInstanceVariable(object_getClass(controller), "_subtitles");
    Class subtitleClass = objc_getClass("Subtitle");
    Ivar bitmapIvar = subtitleClass ? class_getInstanceVariable(subtitleClass, "_bitmap") : NULL;
    if (!subtitlesIvar || !bitmapIvar || ![controller respondsToSelector:@selector(subtitleDidChangeWithBitmap:)]) {
        return;
    }

    NSArray *subtitles = object_getIvar(controller, subtitlesIvar);
    if (![subtitles isKindOfClass:[NSArray class]]) {
        return;
    }
    for (id subtitle in subtitles) {
        id bitmap = object_getIvar(subtitle, bitmapIvar);
        if (bitmap) {
            [(MediaPlayerController *)controller subtitleDidChangeWithBitmap:bitmap];
        }
    }
}

static void (*orig_setShowSubtitles)(id, SEL, BOOL);

static void hook_setShowSubtitles(id self, SEL _cmd, BOOL value) {
    BOOL wasShowing = ControllerShowsSubtitles(self);
    if (orig_setShowSubtitles) {
        orig_setShowSubtitles(self, _cmd, value);
    }
    if (value && !wasShowing) {
        objc_setAssociatedObject(self, kSubtitleRefreshPendingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if (!value) {
        objc_setAssociatedObject(self, kSubtitleRefreshPendingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void (*orig_onRenderSubtitle)(id, SEL);

static void hook_onRenderSubtitle(id self, SEL _cmd) {
    if (orig_onRenderSubtitle) {
        orig_onRenderSubtitle(self, _cmd);
    }
    if (!objc_getAssociatedObject(self, kSubtitleRefreshPendingKey)) {
        return;
    }
    objc_setAssociatedObject(self, kSubtitleRefreshPendingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (ControllerShowsSubtitles(self)) {
        ForceSubtitleRefresh(self);
    }
}

static void (*orig_mediaPlayerDecoderChanged)(id, SEL, BOOL);

// nPlayer's H/W factory notifies before it installs the new decoder, so the
// notification's main-queue block re-reads the still-current S/W decoder and
// writes a stale label. Defer the notification until [nPlayerView decoder]
// reports 2 (H/W), then let the original re-read; on timeout notify anyway so
// the label still reflects the real state.
static const NSUInteger kDecoderNotifyMaxAttempts = 10;

static void PollDecoderThenNotify(nPlayerView *view, SEL _cmd, NSUInteger attempt) {
    if ([view decoder] == 2 || attempt >= kDecoderNotifyMaxAttempts) {
        if (orig_mediaPlayerDecoderChanged) {
            orig_mediaPlayerDecoderChanged(view, _cmd, YES);
        }
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 16 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        PollDecoderThenNotify(view, _cmd, attempt + 1);
    });
}

static void hook_mediaPlayerDecoderChanged(id self, SEL _cmd, BOOL hardware) {
    if (!hardware) {
        if (orig_mediaPlayerDecoderChanged) {
            orig_mediaPlayerDecoderChanged(self, _cmd, hardware);
        }
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        PollDecoderThenNotify((nPlayerView *)self, _cmd, 0);
    });
}

/* ---- FileBrowser: supplemental format recognition -----------------------
 *
 * Fixes typos in nPlayer's extension table (lac3/dtsdh/tif) and recognizes
 * modern audio, video, image, and text extensions without altering native
 * mappings such as .txt (subtitle type 9). */

static NSInteger NPSupplementalItemTypeForExtension(NSString *ext, BOOL includePlaylist) {
    if (![ext isKindOfClass:[NSString class]]) {
        return 0;
    }
    NSString *lower = [ext lowercaseString];
    if ([lower hasPrefix:@"."]) {
        lower = [lower substringFromIndex:1];
    }
    if (lower.length == 0) {
        return 0;
    }

    static NSDictionary<NSString *, NSNumber *> *table = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary<NSString *, NSNumber *> *map = [@{
            /* Audio (5) */
            @"ac3": @5, @"dtshd": @5, @"wv": @5, @"tak": @5, @"thd": @5,
            @"truehd": @5, @"mlp": @5, @"caf": @5, @"amr": @5, @"awb": @5,
            @"3ga": @5, @"m4r": @5, @"qoa": @5,

            /* Video (3) */
            @"ivf": @3, @"obu": @3, @"av1": @3, @"vvc": @3, @"h266": @3,
            @"266": @3, @"h264": @3, @"264": @3, @"hevc": @3, @"h265": @3,
            @"265": @3, @"m2v": @3, @"mp2v": @3, @"mp4v": @3, @"divx": @3,
            @"evo": @3, @"nut": @3, @"y4m": @3, @"rmhd": @3,

            /* Image (7) */
            @"tiff": @7, @"apng": @7, @"icns": @7,

            /* Text / Source (15) — deliberately excludes .txt (subtitle 9) */
            @"c": @15, @"cpp": @15, @"cc": @15, @"h": @15, @"hpp": @15,
            @"hh": @15, @"m": @15, @"mm": @15, @"java": @15, @"php": @15,
            @"mak": @15, @"md": @15, @"json": @15, @"xml": @15, @"yaml": @15,
            @"yml": @15, @"toml": @15, @"ini": @15, @"conf": @15, @"log": @15,
            @"py": @15, @"js": @15, @"ts": @15, @"sh": @15, @"svg": @15,
        } mutableCopy];

        if (@available(iOS 14.0, *)) {
            map[@"webp"] = @7;
        }
        if (@available(iOS 16.0, *)) {
            map[@"avif"] = @7;
        }
        if (@available(iOS 17.0, *)) {
            map[@"jxl"] = @7;
        }
        table = [map copy];
    });

    NSNumber *value = table[lower];
    if (value) {
        return [value integerValue];
    }
    /* asx is only mapped for itemTypeFromExtension: (11); directory
     * enumeration promotes it to a virtual directory (0x30000) natively. */
    if (includePlaylist && [lower isEqualToString:@"asx"]) {
        return 11;
    }
    return 0;
}

static NSString *NPItemExtension(NSDictionary *item) {
    id fileName = item[@"fileName"];
    if ([fileName isKindOfClass:[NSString class]]) {
        NSString *ext = [(NSString *)fileName pathExtension];
        if (ext.length > 0) {
            return ext;
        }
    }
    id name = item[@"name"];
    if ([name isKindOfClass:[NSString class]]) {
        NSString *ext = [(NSString *)name pathExtension];
        if (ext.length > 0) {
            return ext;
        }
    }
    id itemURL = item[@"URL"];
    if ([itemURL isKindOfClass:[NSURL class]]) {
        NSString *ext = [(NSURL *)itemURL pathExtension];
        if (ext.length > 0) {
            return ext;
        }
    }
    return nil;
}

static NSInteger (*orig_itemTypeFromExtension)(id, SEL, NSString *);

static NSInteger hook_itemTypeFromExtension(id self, SEL _cmd, NSString *ext) {
    NSInteger type = orig_itemTypeFromExtension ? orig_itemTypeFromExtension(self, _cmd, ext) : 0;
    if (type != 0) {
        return type;
    }
    return NPSupplementalItemTypeForExtension(ext, YES);
}

typedef void (^NPFileBrowserEnumerateBlock)(id browser, NSDictionary *item, BOOL *stop);
static void (*orig_enumerateForURL)(id, SEL, NSURL *, NPFileBrowserEnumerateBlock, id, id);

static void hook_enumerateForURL(id self, SEL _cmd, NSURL *url,
                                 NPFileBrowserEnumerateBlock usingBlock,
                                 id completion, id failure) {
    if (!orig_enumerateForURL) {
        return;
    }
    if (!usingBlock) {
        orig_enumerateForURL(self, _cmd, url, nil, completion, failure);
        return;
    }
    NPFileBrowserEnumerateBlock wrapped = ^(id browser, NSDictionary *item, BOOL *stop) {
        if ([item isKindOfClass:[NSMutableDictionary class]]) {
            id typeValue = item[@"type"];
            if ([typeValue isKindOfClass:[NSNumber class]] && [typeValue integerValue] == 1) {
                NSInteger mapped = NPSupplementalItemTypeForExtension(NPItemExtension(item), NO);
                if (mapped != 0) {
                    ((NSMutableDictionary *)item)[@"type"] = @(mapped);
                }
            }
        }
        usingBlock(browser, item, stop);
    };
    orig_enumerateForURL(self, _cmd, url, wrapped, completion, failure);
}

static void (*orig_openURL)(id, SEL, NSURL *);

/* Native openURL: misses the branch after case 7 (image), falling straight
 * into viewDocumentWithPlayerItem:. Handle image URLs directly and return. */
static void hook_openURL(id self, SEL _cmd, NSURL *url) {
    if (url && [url respondsToSelector:@selector(pathExtension)]) {
        Class fileBrowserCls = objc_getClass("FileBrowser");
        if ([fileBrowserCls itemTypeFromExtension:[url pathExtension]] == 7) {
            Class itemCls = objc_getClass("MediaPlayerItem");
            Class playlistCls = objc_getClass("MediaPlayerPlaylist");
            MediaPlayerItem *item = [[itemCls alloc] initWithURL:url];
            MediaPlayerPlaylist *playlist = [[playlistCls alloc] initWithItem:item];
            [(FileBrowserBaseViewController *)self viewImageWithPlaylist:playlist];
            return;
        }
    }
    if (orig_openURL) {
        orig_openURL(self, _cmd, url);
    }
}

/* Sniffs only the first 32 bytes of a local file:// WebP for a VP8X chunk
 * with the animation bit (0x02) set (RFC 9649). Never touches remote URLs. */
static BOOL NPIsAnimatedWebPFileURL(NSURL *url) {
    if (!url || ![url isFileURL]) {
        return NO;
    }
    const char *fsPath = [url fileSystemRepresentation];
    if (!fsPath || fsPath[0] == '\0') {
        return NO;
    }
    int fd = open(fsPath, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return NO;
    }
    uint8_t buf[32];
    ssize_t total = 0;
    while (total < (ssize_t)sizeof(buf)) {
        ssize_t n = pread(fd, buf + total, sizeof(buf) - (size_t)total, (off_t)total);
        if (n > 0) {
            total += n;
        } else if (n == 0) {
            break;
        } else if (errno != EINTR) {
            close(fd);
            return NO;
        }
    }
    close(fd);
    if (total < 30) {
        return NO;
    }
    if (memcmp(buf, "RIFF", 4) != 0
        || memcmp(buf + 8, "WEBP", 4) != 0
        || memcmp(buf + 12, "VP8X", 4) != 0) {
        return NO;
    }
    uint32_t vp8xSize = (uint32_t)buf[16]
                      | ((uint32_t)buf[17] << 8)
                      | ((uint32_t)buf[18] << 16)
                      | ((uint32_t)buf[19] << 24);
    if (vp8xSize < 10) {
        return NO;
    }
    return (buf[20] & 0x02) != 0;
}

static void (*orig_loadView)(id, SEL);

/* Native SingleImageViewController only routes .gif to ImageWebView. Route
 * .apng and local animated .webp (iOS 14+) there as well so they animate. */
static void hook_loadView(id self, SEL _cmd) {
    NSURL *url = [[(SingleImageViewController *)self playerItem] URL];
    if (!url) {
        if (orig_loadView) {
            orig_loadView(self, _cmd);
        }
        return;
    }

    NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSString *scheme = [(components ? [components scheme] : [url scheme]) lowercaseString];
    if ([scheme isEqualToString:@"photo-library"] || [scheme isEqualToString:@"assets-library"]) {
        if (orig_loadView) {
            orig_loadView(self, _cmd);
        }
        return;
    }

    NSString *compPath = [components path];
    NSString *ext = [(compPath.length > 0 ? [compPath pathExtension] : [url pathExtension]) lowercaseString];
    BOOL useWebView = [ext isEqualToString:@"apng"];
    if (!useWebView) {
        if (@available(iOS 14.0, *)) {
            useWebView = [ext isEqualToString:@"webp"] && NPIsAnimatedWebPFileURL(url);
        }
    }
    if (!useWebView) {
        if (orig_loadView) {
            orig_loadView(self, _cmd);
        }
        return;
    }

    Class webViewCls = objc_getClass("ImageWebView");
    UIView *webView = [[webViewCls alloc] initWithURL:url];
    [webView setAutoresizingMask:(UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight)];
    [(SingleImageViewController *)self setView:webView];
}

/* ---- QuickTime: modern audio extensions and codec eligibility -----------
 *
 * Appends iOS-supported audio extensions to QuickTime's cached list and
 * widens canUseQuickTimePlugin to admit hev1, Dolby Vision (dvh1/dvhe),
 * hardware-decoded AV1 (av01), and iOS 18+ spatial audio (apac) while keeping
 * container, track, and hardware capability checks strict. */

#define NP_FOURCC_BE(a, b, c, d) \
    (((uint32_t)(uint8_t)(a) << 24) | ((uint32_t)(uint8_t)(b) << 16) | \
     ((uint32_t)(uint8_t)(c) << 8)  |  (uint32_t)(uint8_t)(d))
#define NP_FOURCC_LE(a, b, c, d) \
    (((uint32_t)(uint8_t)(d) << 24) | ((uint32_t)(uint8_t)(c) << 16) | \
     ((uint32_t)(uint8_t)(b) << 8)  |  (uint32_t)(uint8_t)(a))

static inline BOOL NPSubtypeMatchesFourCC(uint32_t subtype, char a, char b, char c, char d) {
    return subtype != 0
        && (subtype == NP_FOURCC_BE(a, b, c, d) || subtype == NP_FOURCC_LE(a, b, c, d));
}

static unsigned long NPTrackULong(NSDictionary *track, NSString *key) {
    id value = track[key];
    return [value respondsToSelector:@selector(unsignedLongValue)] ? [value unsignedLongValue] : 0;
}

typedef Boolean (*VTIsHardwareDecodeSupported_t)(uint32_t codecType);

static BOOL NPAV1HardwareDecodeSupported(void) {
    static BOOL supported = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        VTIsHardwareDecodeSupported_t fn =
            (VTIsHardwareDecodeSupported_t)dlsym(RTLD_DEFAULT, "VTIsHardwareDecodeSupported");
        if (fn) {
            supported = fn(NP_FOURCC_BE('a', 'v', '0', '1')) != 0;
        }
    });
    return supported;
}

static NSArray<NSString *> *(*orig_availableQuickTimeAudioFileExtensions)(id, SEL);

static NSArray<NSString *> *hook_availableQuickTimeAudioFileExtensions(id self, SEL _cmd) {
    NSArray<NSString *> *orig = orig_availableQuickTimeAudioFileExtensions
        ? orig_availableQuickTimeAudioFileExtensions(self, _cmd)
        : nil;
    if (![orig isKindOfClass:[NSArray class]]) {
        return orig;
    }
    NSMutableArray<NSString *> *result = [orig mutableCopy];
    for (NSString *ext in @[@"wav", @"caf", @"amr", @"ac3", @"ec3", @"eac3", @"m4r"]) {
        if (![result containsObject:ext]) {
            [result addObject:ext];
        }
    }
    return [result copy];
}

static BOOL (*orig_canUseQuickTimePlugin)(id, SEL);

static BOOL hook_canUseQuickTimePlugin(id self, SEL _cmd) {
    if (orig_canUseQuickTimePlugin && orig_canUseQuickTimePlugin(self, _cmd)) {
        return YES;
    }

    Class controllerCls = objc_getClass("MediaPlayerController");
    Ivar unavailIvar = controllerCls ? class_getInstanceVariable(controllerCls, "_unavailableQuicktimePlugin") : NULL;
    Ivar playerIvar = controllerCls ? class_getInstanceVariable(controllerCls, "_mediaPlayer") : NULL;
    if (!unavailIvar || !playerIvar) {
        return NO;
    }
    uint8_t unavailable = *((const uint8_t *)(__bridge const void *)self + ivar_getOffset(unavailIvar));
    if (unavailable != 0) {
        return NO;
    }
    id mediaPlayer = object_getIvar(self, playerIvar);
    if (!mediaPlayer
        || ![mediaPlayer respondsToSelector:@selector(fileFormat)]
        || ![mediaPlayer respondsToSelector:@selector(videoTracks)]
        || ![mediaPlayer respondsToSelector:@selector(currentVideoTrackIndex)]
        || ![mediaPlayer respondsToSelector:@selector(audioTracks)]
        || ![mediaPlayer respondsToSelector:@selector(currentAudioTrackIndex)]
        || ![mediaPlayer respondsToSelector:@selector(mediaTypes)]) {
        return NO;
    }

    id<MediaPlayer> player = (id<MediaPlayer>)mediaPlayer;
    NSString *rawFormat = [player fileFormat];
    if (![rawFormat isKindOfClass:[NSString class]] || rawFormat.length == 0) {
        return NO;
    }

    static NSSet<NSString *> *commonFormats = nil;
    static dispatch_once_t formatOnce;
    dispatch_once(&formatOnce, ^{
        commonFormats = [NSSet setWithArray:@[
            @"mp4", @"mp3", @"hls", @"aiff", @"aac", @"flac",
            @"wav", @"caf", @"amr", @"ac3", @"eac3",
        ]];
    });

    Class qtCls = objc_getClass("QuickTimePlayerView");
    Class qtExCls = objc_getClass("QuickTimePlayerViewEx");
    BOOL isQTInstance = (qtCls && [mediaPlayer isKindOfClass:qtCls])
                     || (qtExCls && [mediaPlayer isKindOfClass:qtExCls]);
    BOOL formatAllowed = NO;
    for (NSString *part in [rawFormat componentsSeparatedByString:@","]) {
        NSString *token = [part lowercaseString];
        if ([commonFormats containsObject:token]
            || (isQTInstance && [token isEqualToString:@"3gp"])) {
            formatAllowed = YES;
            break;
        }
    }
    if (!formatAllowed) {
        return NO;
    }

    NSArray *videoTracks = [player videoTracks];
    if ([videoTracks isKindOfClass:[NSArray class]] && videoTracks.count > 0) {
        NSInteger vIdx = [player currentVideoTrackIndex];
        if (vIdx >= 0) {
            if ((NSUInteger)vIdx >= videoTracks.count
                || ![videoTracks[(NSUInteger)vIdx] isKindOfClass:[NSDictionary class]]) {
                return NO;
            }
            NSDictionary *vTrack = videoTracks[(NSUInteger)vIdx];
            unsigned long vCodec = NPTrackULong(vTrack, @"CodecID");
            uint32_t vSub = (uint32_t)NPTrackULong(vTrack, @"Subtype");
            Class selfCls = [self class];

            if (vCodec == 27 || NPSubtypeMatchesFourCC(vSub, 'a', 'v', 'c', '1')) {
                id profileObj = vTrack[@"Profile"];
                if ([profileObj respondsToSelector:@selector(integerValue)]
                    && [profileObj integerValue] == 110) {
                    if (![selfCls respondsToSelector:@selector(isH264Hi10PHardwareDecodingSupported)]
                        || ![selfCls isH264Hi10PHardwareDecodingSupported]) {
                        return NO;
                    }
                }
            } else if (vCodec == 12 || vCodec == 4
                       || NPSubtypeMatchesFourCC(vSub, 'm', 'p', '4', 'v')
                       || NPSubtypeMatchesFourCC(vSub, 'h', '2', '6', '3')) {
                /* Allowed MPEG-4 / H.263 video track. */
            } else if (vCodec == 173
                       || NPSubtypeMatchesFourCC(vSub, 'h', 'v', 'c', '1')
                       || NPSubtypeMatchesFourCC(vSub, 'h', 'e', 'v', '1')
                       || NPSubtypeMatchesFourCC(vSub, 'd', 'v', 'h', '1')
                       || NPSubtypeMatchesFourCC(vSub, 'd', 'v', 'h', 'e')) {
                if (![selfCls respondsToSelector:@selector(isHEVCHardwareDecodingSupported)]
                    || ![selfCls isHEVCHardwareDecodingSupported]) {
                    return NO;
                }
            } else if (vCodec == 32797 || vCodec == 226
                       || NPSubtypeMatchesFourCC(vSub, 'a', 'v', '0', '1')) {
                if (!NPAV1HardwareDecodeSupported()) {
                    return NO;
                }
            } else {
                return NO;
            }
        }
    }

    NSArray *audioTracks = [player audioTracks];
    if ([audioTracks isKindOfClass:[NSArray class]] && audioTracks.count > 0) {
        NSInteger aIdx = [player currentAudioTrackIndex];
        if (aIdx >= 0) {
            if ((NSUInteger)aIdx >= audioTracks.count
                || ![audioTracks[(NSUInteger)aIdx] isKindOfClass:[NSDictionary class]]) {
                return NO;
            }
            if (([player mediaTypes] & 1) != 0) {
                NSDictionary *aTrack = audioTracks[(NSUInteger)aIdx];
                unsigned long aCodec = NPTrackULong(aTrack, @"CodecID");
                uint32_t aSub = (uint32_t)NPTrackULong(aTrack, @"Subtype");
                BOOL audioAllowed =
                    aCodec == 86018 || NPSubtypeMatchesFourCC(aSub, 'a', 'a', 'c', ' ')
                    || aCodec == 86032 || NPSubtypeMatchesFourCC(aSub, 'a', 'l', 'a', 'c')
                    || aCodec == 86066 || NPSubtypeMatchesFourCC(aSub, 'Q', 'D', 'M', 'C')
                    || aCodec == 86035 || NPSubtypeMatchesFourCC(aSub, 'Q', 'D', 'M', '2')
                    || aCodec == 69632 || NPSubtypeMatchesFourCC(aSub, 'i', 'm', 'a', '4')
                    || aCodec == 73728 || NPSubtypeMatchesFourCC(aSub, 's', 'a', 'm', 'r')
                    || aCodec == 73729 || NPSubtypeMatchesFourCC(aSub, 's', 'a', 'w', 'b')
                    || aCodec == 86019 || NPSubtypeMatchesFourCC(aSub, 'a', 'c', '-', '3')
                    || aCodec == 86056 || NPSubtypeMatchesFourCC(aSub, 'e', 'c', '-', '3');
                if (!audioAllowed) {
                    if (@available(iOS 18.0, *)) {
                        audioAllowed = NPSubtypeMatchesFourCC(aSub, 'a', 'p', 'a', 'c');
                    }
                }
                if (!audioAllowed) {
                    return NO;
                }
            }
        }
    }

    return YES;
}

static void InstallHooks(void) {
    MSHookMessageEx_t hook = ResolveMSHookMessageEx();
    if (!hook) {
        NSLog(@"[nPlayerEnhance] MSHookMessageEx unavailable, tweak inactive");
        return;
    }

    Class displayLink = objc_getClass("CADisplayLink");
    if (displayLink && class_getInstanceMethod(displayLink, @selector(setFrameInterval:))) {
        hook(displayLink, @selector(setFrameInterval:), (IMP)hook_setFrameInterval, (IMP *)&orig_setFrameInterval);
    }

    Class settingsBase = objc_getClass("GlobalSettingsBaseController");
    if (settingsBase && class_getInstanceMethod(settingsBase, @selector(initWithSections:))) {
        hook(settingsBase, @selector(initWithSections:), (IMP)hook_initWithSections, (IMP *)&orig_initWithSections);
    }

    Class ppSettings = objc_getClass("MediaPlayerVideoPostProcessingSettingController");
    if (ppSettings && class_getInstanceMethod(ppSettings, @selector(refresh))) {
        hook(ppSettings, @selector(refresh), (IMP)hook_ppRefresh, (IMP *)&orig_ppRefresh);
    }

    Class playerConfig = objc_getClass("MediaPlayerConfig");
    if (playerConfig) {
        if (class_getInstanceMethod(playerConfig, @selector(setObject:forKey:))) {
            hook(playerConfig, @selector(setObject:forKey:), (IMP)hook_setObjectForKey, (IMP *)&orig_setObjectForKey);
        }
        Class playerConfigMeta = object_getClass((id)playerConfig);
        if (playerConfigMeta && class_getInstanceMethod(playerConfigMeta, @selector(availableQuickTimeAudioFileExtensions))) {
            hook(playerConfigMeta, @selector(availableQuickTimeAudioFileExtensions),
                 (IMP)hook_availableQuickTimeAudioFileExtensions,
                 (IMP *)&orig_availableQuickTimeAudioFileExtensions);
        }
    }

    Class playerController = objc_getClass("MediaPlayerController");
    if (playerController && class_getInstanceMethod(playerController, @selector(setShowSubtitles:))) {
        hook(playerController, @selector(setShowSubtitles:), (IMP)hook_setShowSubtitles, (IMP *)&orig_setShowSubtitles);
    }
    if (playerController && class_getInstanceMethod(playerController, @selector(onRenderSubtitle))) {
        hook(playerController, @selector(onRenderSubtitle), (IMP)hook_onRenderSubtitle, (IMP *)&orig_onRenderSubtitle);
    }
    if (playerController
        && class_getInstanceMethod(playerController, @selector(canUseQuickTimePlugin))
        && class_getInstanceVariable(playerController, "_unavailableQuicktimePlugin")
        && class_getInstanceVariable(playerController, "_mediaPlayer")) {
        hook(playerController, @selector(canUseQuickTimePlugin),
             (IMP)hook_canUseQuickTimePlugin, (IMP *)&orig_canUseQuickTimePlugin);
    }

    Class playerView = objc_getClass("nPlayerView");
    if (playerView && class_getInstanceMethod(playerView, @selector(mediaPlayerDecoderChanged:))) {
        hook(playerView, @selector(mediaPlayerDecoderChanged:), (IMP)hook_mediaPlayerDecoderChanged, (IMP *)&orig_mediaPlayerDecoderChanged);
    }

    Class fileBrowser = objc_getClass("FileBrowser");
    Class fileBrowserMeta = fileBrowser ? object_getClass((id)fileBrowser) : Nil;
    BOOL hasItemTypeFromExt = fileBrowserMeta
        && class_getInstanceMethod(fileBrowserMeta, @selector(itemTypeFromExtension:));
    if (fileBrowser) {
        if (hasItemTypeFromExt) {
            hook(fileBrowserMeta, @selector(itemTypeFromExtension:),
                 (IMP)hook_itemTypeFromExtension, (IMP *)&orig_itemTypeFromExtension);
        }
        if (class_getInstanceMethod(fileBrowser, @selector(_enumerateForURL:usingBlock:completion:failure:))) {
            hook(fileBrowser, @selector(_enumerateForURL:usingBlock:completion:failure:),
                 (IMP)hook_enumerateForURL, (IMP *)&orig_enumerateForURL);
        }
    }

    Class fileBrowserVC = objc_getClass("FileBrowserBaseViewController");
    Class itemCls = objc_getClass("MediaPlayerItem");
    Class playlistCls = objc_getClass("MediaPlayerPlaylist");
    if (hasItemTypeFromExt
        && fileBrowserVC
        && class_getInstanceMethod(fileBrowserVC, @selector(openURL:))
        && class_getInstanceMethod(fileBrowserVC, @selector(viewImageWithPlaylist:))
        && itemCls && class_getInstanceMethod(itemCls, @selector(initWithURL:))
        && playlistCls && class_getInstanceMethod(playlistCls, @selector(initWithItem:))) {
        hook(fileBrowserVC, @selector(openURL:), (IMP)hook_openURL, (IMP *)&orig_openURL);
    }

    Class singleImageVC = objc_getClass("SingleImageViewController");
    Class imageWebViewCls = objc_getClass("ImageWebView");
    if (singleImageVC
        && class_getInstanceMethod(singleImageVC, @selector(loadView))
        && class_getInstanceMethod(singleImageVC, @selector(playerItem))
        && itemCls && class_getInstanceMethod(itemCls, @selector(URL))
        && imageWebViewCls && class_getInstanceMethod(imageWebViewCls, @selector(initWithURL:))) {
        hook(singleImageVC, @selector(loadView), (IMP)hook_loadView, (IMP *)&orig_loadView);
    }
}

%ctor {
    @autoreleasepool {
        InstallHooks();
    }
}
