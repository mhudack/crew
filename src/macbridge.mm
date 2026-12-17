#include "macbridge.h"

#import <AppKit/AppKit.h>
#import <UserNotifications/UserNotifications.h>
#import <objc/runtime.h>

#include <QGuiApplication>
#include <QHash>
#include <QMetaObject>
#include <QMutex>
#include <QMutexLocker>
#include <QPointer>
#include <QProcess>
#include <QStringList>
#include <QUuid>

namespace {

static const void *kDisableWindowMoveKey = &kDisableWindowMoveKey;
static BOOL (*gOrigCanMove)(id, SEL) = nullptr;

// Qt's translucent QNSView inherits NSView's default mouseDownCanMoveWindow=YES,
// which causes NSThemeFrame to hijack drags on interactive QML controls (like
// tabs) inside the 40pt unified titlebar. Returning NO lets QML decide: tabs
// receive drags to reorder, while empty titlebar space calls startSystemMove().
static BOOL crewMouseDownCanMoveWindow(id self, SEL _cmd) {
    NSView *view = (NSView *)self;
    if (view.window && objc_getAssociatedObject(view.window, kDisableWindowMoveKey))
        return NO;
    return gOrigCanMove ? gOrigCanMove(self, _cmd) : NO;
}

void disableNativeTitlebarDrag(NSWindow *nsWin, NSView *view) {
    if (!nsWin || !view)
        return;
    objc_setAssociatedObject(nsWin, kDisableWindowMoveKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = [view class];
        SEL sel = @selector(mouseDownCanMoveWindow);
        Method m = class_getInstanceMethod(cls, sel);
        gOrigCanMove = m ? reinterpret_cast<BOOL (*)(id, SEL)>(method_getImplementation(m)) : nullptr;
        const char *types = m ? method_getTypeEncoding(m) : "B@:";
        if (!class_addMethod(cls, sel, reinterpret_cast<IMP>(crewMouseDownCanMoveWindow), types) && m)
            method_setImplementation(m, reinterpret_cast<IMP>(crewMouseDownCanMoveWindow));
    });
}

bool isCocoaPlatform() {
    return QGuiApplication::platformName() == QLatin1String("cocoa");
}

NSWindow *nsWindowFor(QWindow *window) {
    if (!window || !isCocoaPlatform())
        return nil;
    NSView *view = (__bridge NSView *)reinterpret_cast<void *>(window->winId());
    return view ? [view window] : nil;
}

NSColor *nsColorFromQColor(const QColor &c) {
    if (!c.isValid())
        return [NSColor windowBackgroundColor];
    return [NSColor colorWithSRGBRed:c.redF() green:c.greenF() blue:c.blueF() alpha:c.alphaF()];
}

NSAppearance *appearanceFor(bool light) {
    return [NSAppearance appearanceNamed:(light ? NSAppearanceNameAqua : NSAppearanceNameDarkAqua)];
}

static NSString *const kCrewVibrancyId = @"crew.vibrancy";

bool applyUnifiedTitlebar(QWindow *window, NSWindow *nsWin, bool light, const QColor &background) {
    if (!window || !nsWin)
        return false;

#if QT_VERSION >= QT_VERSION_CHECK(6, 9, 0)
    // Tell Qt's Cocoa QPA about the full-size transparent titlebar so fullscreen
    // transitions preserve NSWindowStyleMaskFullSizeContentView instead of
    // resetting styleMask and pushing the content view below the window controls.
    const Qt::WindowFlags unifiedFlags = Qt::ExpandedClientAreaHint | Qt::NoTitleBarBackgroundHint;
    if ((window->flags() & unifiedFlags) != unifiedFlags)
        window->setFlags(window->flags() | unifiedFlags);
#endif

    if ((nsWin.styleMask & NSWindowStyleMaskFullSizeContentView) == 0)
        nsWin.styleMask |= NSWindowStyleMaskFullSizeContentView;
    nsWin.titlebarAppearsTransparent = YES;
    nsWin.titleVisibility = NSWindowTitleHidden;
    nsWin.movableByWindowBackground = NO;
    nsWin.appearance = appearanceFor(light);
    const bool isFullScreen = (nsWin.styleMask & NSWindowStyleMaskFullScreen) != 0;
    if (isFullScreen) {
        // Detach the empty toolbar in fullscreen so AppKit doesn't place a
        // visible 40pt NSToolbarFullScreenWindow directly over AgentTabBar.
        if (nsWin.toolbar)
            nsWin.toolbar = nil;
    } else {
        if (!nsWin.toolbar) {
            NSToolbar *toolbar = [[NSToolbar alloc] initWithIdentifier:@"crew.titlebar"];
            toolbar.allowsUserCustomization = NO;
            toolbar.autosavesConfiguration = NO;
            nsWin.toolbar = toolbar;
        }
        if (@available(macOS 11.0, *)) {
            nsWin.toolbarStyle = NSWindowToolbarStyleUnifiedCompact;
            nsWin.titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;
        }
    }

    bool hasVibrancy = false;
    NSView *contentView = nsWin.contentView;
    disableNativeTitlebarDrag(nsWin, contentView);
    NSView *frameView = contentView ? contentView.superview : nil;
    if (contentView && frameView) {
        NSVisualEffectView *effectView = nil;
        for (NSView *sub in frameView.subviews) {
            if ([sub isKindOfClass:[NSVisualEffectView class]]
                && [sub.identifier isEqualToString:kCrewVibrancyId]) {
                effectView = static_cast<NSVisualEffectView *>(sub);
                break;
            }
        }
        if (!effectView) {
            effectView = [[NSVisualEffectView alloc] initWithFrame:frameView.bounds];
            effectView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            effectView.blendingMode = NSVisualEffectBlendingModeBehindWindow;
            effectView.material = NSVisualEffectMaterialSidebar;
            effectView.state = NSVisualEffectStateFollowsWindowActiveState;
            effectView.identifier = kCrewVibrancyId;
            [frameView addSubview:effectView positioned:NSWindowBelow relativeTo:contentView];
        }
        nsWin.opaque = NO;
        nsWin.backgroundColor = [NSColor clearColor];
        hasVibrancy = true;
    } else {
        nsWin.backgroundColor = nsColorFromQColor(background);
    }

    return hasVibrancy;
}

} // namespace

struct MacBridge::Impl {
    QPointer<QWindow> window;
    __weak NSWindow *observedWindow = nil;
    NSMutableArray<id> *observers = nil;
    bool light = false;
    QColor background;

    ~Impl() { clearObservers(); }

    void clearObservers() {
        if (!observers)
            return;
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        for (id token in observers)
            [nc removeObserver:token];
        [observers removeAllObjects];
        observedWindow = nil;
    }
};

MacBridge::MacBridge(QObject *parent) : QObject(parent) {}

MacBridge::~MacBridge() {
    @autoreleasepool {
        m_impl.reset();
    }
}

int MacBridge::trafficLightWidth() const { return isCocoaPlatform() ? 72 : 0; }

int MacBridge::titleBarHeight() const { return isCocoaPlatform() ? 40 : 0; }

void MacBridge::attachWindow(QWindow *window, bool light, const QColor &background) {
    if (!isCocoaPlatform())
        return;
    @autoreleasepool {
        NSWindow *nsWin = nsWindowFor(window);
        if (!nsWin)
            return;

        if (!m_impl)
            m_impl = std::make_unique<Impl>();
        m_impl->window = window;
        m_impl->light = light;
        m_impl->background = background;

        const bool hasVibrancy = applyUnifiedTitlebar(window, nsWin, light, background);

        if (m_impl->observedWindow != nsWin) {
            m_impl->clearObservers();
            m_impl->observers = [NSMutableArray array];
            m_impl->observedWindow = nsWin;

            NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
            NSOperationQueue *mainQueue = [NSOperationQueue mainQueue];
            QPointer<MacBridge> self(this);
            QPointer<QWindow> qwin(window);
            __weak NSWindow *weakWin = nsWin;

            auto addObserver = [&](NSNotificationName name, void (^handler)(NSNotification *)) {
                id token = [nc addObserverForName:name object:nsWin queue:mainQueue usingBlock:handler];
                [m_impl->observers addObject:token];
            };

            addObserver(NSWindowWillEnterFullScreenNotification, ^(NSNotification *) {
                if (NSWindow *win = weakWin)
                    win.toolbar = nil;
                if (!self || self->m_fullScreen)
                    return;
                self->m_fullScreen = true;
                emit self->changed();
            });

            addObserver(NSWindowWillExitFullScreenNotification, ^(NSNotification *) {
                if (!self || !self->m_fullScreen)
                    return;
                self->m_fullScreen = false;
                emit self->changed();
            });

            auto syncAfterTransition = ^(NSNotification *) {
                NSWindow *win = weakWin;
                if (!self || !self->m_impl || !qwin || !win)
                    return;
                const bool vibrancyNow = applyUnifiedTitlebar(qwin, win, self->m_impl->light, self->m_impl->background);
                const bool fullScreenNow = (win.styleMask & NSWindowStyleMaskFullScreen) != 0;
                const bool dirty = (self->m_vibrancy != vibrancyNow || self->m_fullScreen != fullScreenNow);
                self->m_vibrancy = vibrancyNow;
                self->m_fullScreen = fullScreenNow;
                if (dirty)
                    emit self->changed();
            };

            addObserver(NSWindowDidEnterFullScreenNotification, syncAfterTransition);
            addObserver(NSWindowDidExitFullScreenNotification, syncAfterTransition);

            addObserver(NSWindowWillCloseNotification, ^(NSNotification *) {
                if (self && self->m_impl)
                    self->m_impl->clearObservers();
            });
        }

        const bool isFullScreen = (nsWin.styleMask & NSWindowStyleMaskFullScreen) != 0;
        const bool dirty = (!m_active || m_vibrancy != hasVibrancy || m_fullScreen != isFullScreen);
        m_active = true;
        m_vibrancy = hasVibrancy;
        m_fullScreen = isFullScreen;
        if (dirty)
            emit changed();
    }
}

void MacBridge::updateAppearance(QWindow *window, bool light, const QColor &background) {
    if (!isCocoaPlatform())
        return;
    @autoreleasepool {
        if (m_impl) {
            m_impl->light = light;
            m_impl->background = background;
        }
        NSWindow *nsWin = nsWindowFor(window);
        if (!nsWin)
            return;
        nsWin.appearance = appearanceFor(light);
        if (!m_vibrancy)
            nsWin.backgroundColor = nsColorFromQColor(background);
    }
}

void MacBridge::setDockBadge(int count) {
    if (!isCocoaPlatform())
        return;
    @autoreleasepool {
        if (!NSApp)
            return;
        NSApp.dockTile.badgeLabel = count > 0 ? [NSString stringWithFormat:@"%d", count] : @"";
    }
}

void MacBridge::requestAttention() {
    if (!isCocoaPlatform())
        return;
    @autoreleasepool {
        if (NSApp && !NSApp.active)
            [NSApp requestUserAttention:NSInformationalRequest];
    }
}

void MacBridge::zoomWindow(QWindow *window) {
    if (!isCocoaPlatform())
        return;
    @autoreleasepool {
        if (NSWindow *nsWin = nsWindowFor(window))
            [nsWin performZoom:nil];
    }
}

void MacBridge::minimizeWindow(QWindow *window) {
    if (!isCocoaPlatform())
        return;
    @autoreleasepool {
        if (NSWindow *nsWin = nsWindowFor(window))
            [nsWin performMiniaturize:nil];
    }
}

void MacBridge::hideApp() {
    if (!isCocoaPlatform())
        return;
    @autoreleasepool {
        if (NSApp)
            [NSApp hide:nil];
    }
}

namespace {

struct NotificationCallbacks {
    QMutex mutex;
    QHash<QString, std::function<void()>> map;
    QStringList order;

    void insert(const QString &id, std::function<void()> cb) {
        if (!cb || id.isEmpty())
            return;
        QMutexLocker lock(&mutex);
        map.insert(id, std::move(cb));
        order.removeAll(id);
        order.append(id);
        while (order.size() > 32)
            map.remove(order.takeFirst());
    }

    std::function<void()> take(const QString &id) {
        QMutexLocker lock(&mutex);
        order.removeAll(id);
        return map.take(id);
    }
};

NotificationCallbacks &notificationCallbacks() {
    static NotificationCallbacks callbacks;
    return callbacks;
}

bool isAppBundle() {
    NSBundle *bundle = [NSBundle mainBundle];
    return bundle && bundle.bundleIdentifier.length > 0 && [bundle.bundlePath hasSuffix:@".app"];
}

} // namespace

@interface CrewNotificationDelegate : NSObject <UNUserNotificationCenterDelegate>
@end

@implementation CrewNotificationDelegate

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions options))completionHandler {
    (void)center;
    (void)notification;
    if (@available(macOS 11.0, *)) {
        completionHandler(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionSound);
    } else {
        completionHandler(UNNotificationPresentationOptionAlert | UNNotificationPresentationOptionSound);
    }
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
didReceiveNotificationResponse:(UNNotificationResponse *)response
         withCompletionHandler:(void (^)(void))completionHandler {
    (void)center;
    NSString *nsId = response.notification.request.identifier;
    const QString qid = nsId ? QString::fromNSString(nsId) : QString();
    dispatch_async(dispatch_get_main_queue(), ^{
        if (NSApp)
            [NSApp activateIgnoringOtherApps:YES];
    });
    if (auto cb = notificationCallbacks().take(qid)) {
        if (QCoreApplication *app = QCoreApplication::instance())
            QMetaObject::invokeMethod(app, [cb = std::move(cb)]() { cb(); }, Qt::QueuedConnection);
    }
    completionHandler();
}

@end

bool MacBridge::showNotification(const QString &id, const QString &title, const QString &body,
                                 std::function<void()> onActivate) {
    if (!isCocoaPlatform())
        return false;
    @autoreleasepool {
        const QString resolvedId = id.trimmed().isEmpty()
            ? QUuid::createUuid().toString(QUuid::WithoutBraces)
            : id.trimmed();
        if (isAppBundle()) {
            static CrewNotificationDelegate *delegate = nil;
            static dispatch_once_t once;
            dispatch_once(&once, ^{
                delegate = [[CrewNotificationDelegate alloc] init];
                [UNUserNotificationCenter currentNotificationCenter].delegate = delegate;
            });
            if (onActivate)
                notificationCallbacks().insert(resolvedId, std::move(onActivate));

            NSString *nsId = resolvedId.toNSString();
            NSString *nsTitle = title.toNSString();
            NSString *nsBody = body.toNSString();
            UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
            [center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound
                                                     | UNAuthorizationOptionBadge)
                                  completionHandler:^(BOOL granted, NSError *error) {
                                      (void)error;
                                      if (!granted)
                                          return;
                                      UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
                                      content.title = nsTitle;
                                      content.body = nsBody;
                                      content.sound = [UNNotificationSound defaultSound];
                                      UNNotificationRequest *req =
                                          [UNNotificationRequest requestWithIdentifier:nsId
                                                                               content:content
                                                                               trigger:nil];
                                      [center addNotificationRequest:req withCompletionHandler:nil];
                                  }];
            return true;
        }
        const QString script = QStringLiteral(
            "on run argv\n"
            "  display notification (item 2 of argv) with title (item 1 of argv)\n"
            "end run");
        return QProcess::startDetached(QStringLiteral("osascript"),
                                       {QStringLiteral("-e"), script, QStringLiteral("--"), title, body});
    }
}
