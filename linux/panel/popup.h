// The popup's window and its D-Bus face (frontends/linux-panel.md §1): the
// tray calls Toggle with where the icon was clicked; the window opens beside
// the panel holding the icon, and closes on a second click, Escape, or when
// it loses focus.
#pragma once

#include <QObject>
#include <QPoint>

class QQuickWindow;

namespace tsync {

class Popup : public QObject
{
    Q_OBJECT
    Q_CLASSINFO("D-Bus Interface", "org.tsync.Panel")
public:
    explicit Popup(QQuickWindow *window, QObject *parent = nullptr);

    /// Shows the window near [at], a point in global coordinates; (0, 0) is a
    /// host that gave none.
    void open(QPoint at);

public Q_SLOTS:
    Q_SCRIPTABLE void Toggle(int x, int y);
    Q_INVOKABLE void hide();

private:
    void place(QPoint at);

    QQuickWindow *m_window;
    bool m_layerShell;
};

}
