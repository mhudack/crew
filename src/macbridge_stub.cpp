#include "macbridge.h"

struct MacBridge::Impl {};

MacBridge::MacBridge(QObject *parent) : QObject(parent) {}
MacBridge::~MacBridge() = default;

int MacBridge::trafficLightWidth() const { return 0; }
int MacBridge::titleBarHeight() const { return 0; }

void MacBridge::attachWindow(QWindow *, bool, const QColor &) {}
void MacBridge::updateAppearance(QWindow *, bool, const QColor &) {}
void MacBridge::setDockBadge(int) {}
void MacBridge::requestAttention() {}
void MacBridge::zoomWindow(QWindow *) {}
void MacBridge::minimizeWindow(QWindow *) {}
void MacBridge::hideApp() {}
bool MacBridge::showNotification(const QString &, const QString &, const QString &, std::function<void()>) {
    return false;
}
