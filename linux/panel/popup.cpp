#include "popup.h"

#include <LayerShellQt/Window>
#include <QGuiApplication>
#include <QQuickWindow>
#include <QScreen>

namespace tsync {

Popup::Popup(QQuickWindow *window, QObject *parent)
    : QObject(parent)
    , m_window(window)
    , m_layerShell(QGuiApplication::platformName() == QLatin1String("wayland"))
{
    // A Wayland client cannot place its own window; a layer surface is how a
    // panel's popup sits beside the panel. It must be set up before the
    // window is first shown.
    if (m_layerShell) {
        auto *layer = LayerShellQt::Window::get(m_window);
        layer->setLayer(LayerShellQt::Window::LayerTop);
        layer->setKeyboardInteractivity(LayerShellQt::Window::KeyboardInteractivityOnDemand);
        layer->setScope(QStringLiteral("tsync-panel"));
        layer->setExclusiveZone(0);
    } else {
        m_window->setFlags(Qt::Tool | Qt::FramelessWindowHint | Qt::WindowStaysOnTopHint);
    }
}

void Popup::place(QPoint at)
{
    QScreen *screen = at.isNull() ? nullptr : QGuiApplication::screenAt(at);
    if (!screen)
        screen = QGuiApplication::primaryScreen();
    const QRect area = screen->geometry();
    const QPoint point = at.isNull() ? area.bottomRight() : at;
    const bool below = point.y() < area.center().y();
    const bool right = point.x() > area.center().x();
    const int width = m_window->width();
    const int height = m_window->height();
    m_window->setScreen(screen);
    if (m_layerShell) {
        auto *layer = LayerShellQt::Window::get(m_window);
        LayerShellQt::Window::Anchors anchors;
        anchors |= below ? LayerShellQt::Window::AnchorTop : LayerShellQt::Window::AnchorBottom;
        anchors |= right ? LayerShellQt::Window::AnchorRight : LayerShellQt::Window::AnchorLeft;
        layer->setAnchors(anchors);
        // Centred on the icon along the panel, kept on the screen.
        const int along = right ? area.right() - point.x() : point.x() - area.left();
        const int margin = std::max(0, std::min(along - width / 2, area.width() - width));
        layer->setMargins(right ? QMargins(0, 0, margin, 0) : QMargins(margin, 0, 0, 0));
    } else {
        const QRect available = screen->availableGeometry();
        const int x = std::clamp(point.x() - width / 2, available.left(), available.right() - width);
        const int y = below ? std::max(point.y(), available.top()) : std::min(point.y(), available.bottom()) - height;
        m_window->setPosition(x, std::clamp(y, available.top(), available.bottom() - height));
    }
}

void Popup::open(QPoint at)
{
    place(at);
    m_window->show();
    m_window->requestActivate();
}

void Popup::hide()
{
    m_window->hide();
}

void Popup::Toggle(int x, int y)
{
    if (m_window->isVisible())
        hide();
    else
        open(QPoint(x, y));
}

}
