#pragma once

#include <QColor>
#include <QObject>
#include <QWindow>

#include <functional>
#include <memory>

// Native macOS AppKit integration (unified transparent titlebar, sidebar
// vibrancy, window appearance sync, Dock badge, and standard window actions).
// Safely no-ops on non-macOS platforms and when Qt runs offscreen (tests).
class MacBridge : public QObject {
    Q_OBJECT
    Q_PROPERTY(bool active READ active NOTIFY changed)
    Q_PROPERTY(bool vibrancy READ vibrancy NOTIFY changed)
    Q_PROPERTY(bool fullScreen READ fullScreen NOTIFY changed)
    Q_PROPERTY(int trafficLightWidth READ trafficLightWidth CONSTANT)
    Q_PROPERTY(int titleBarHeight READ titleBarHeight CONSTANT)

public:
    explicit MacBridge(QObject *parent = nullptr);
    ~MacBridge() override;

    bool active() const { return m_active; }
    bool vibrancy() const { return m_vibrancy; }
    bool fullScreen() const { return m_fullScreen; }
    int trafficLightWidth() const;
    int titleBarHeight() const;

    Q_INVOKABLE void attachWindow(QWindow *window, bool light, const QColor &background);
    Q_INVOKABLE void updateAppearance(QWindow *window, bool light, const QColor &background);
    Q_INVOKABLE void setDockBadge(int count);
    Q_INVOKABLE void requestAttention();
    Q_INVOKABLE void zoomWindow(QWindow *window);
    Q_INVOKABLE void minimizeWindow(QWindow *window);
    Q_INVOKABLE void hideApp();

    // Delivers a native macOS desktop notification (UNUserNotificationCenter
    // when running as Crew.app, osascript fallback when unbundled). Returns
    // false on non-macOS platforms or when running offscreen.
    static bool showNotification(const QString &id, const QString &title, const QString &body,
                                 std::function<void()> onActivate = {});

signals:
    void changed();

private:
    struct Impl;
    std::unique_ptr<Impl> m_impl;
    bool m_active = false;
    bool m_vibrancy = false;
    bool m_fullScreen = false;
};
