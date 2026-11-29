// tsync-panel: the window the tray icon opens (frontends/linux-panel.md).
// One runs per session; a second start hands its click to the first.
#include <QCommandLineParser>
#include <QDBusConnection>
#include <QDBusConnectionInterface>
#include <QDBusMessage>
#include <QGuiApplication>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QQuickStyle>
#include <QQuickWindow>
#include <QTimer>

#include <cstdio>

#include "popup.h"
#include "tray.h"

static const QString serviceName = QStringLiteral("org.tsync.Panel");

// With --grab, a page that loads with a Qt warning does not work as written,
// except for KIconThemes' warnings about icon themes the distribution lacks.
static int warnings = 0;

static void countWarnings(QtMsgType type, const QMessageLogContext &context, const QString &message)
{
    const QLatin1String category(context.category ? context.category : "");
    if (type == QtDebugMsg || type == QtInfoMsg || category == QLatin1String("kf.iconthemes"))
        return;
    warnings++;
    fprintf(stderr, "%s:%d: [%s] %s\n", context.file ? context.file : "", context.line, context.category ? context.category : "",
            qPrintable(message));
}

static QPoint parsePoint(const QString &text)
{
    const QStringList parts = text.split(QLatin1Char(','));
    if (parts.size() != 2)
        return {};
    return QPoint(parts[0].toInt(), parts[1].toInt());
}

int main(int argc, char **argv)
{
    QGuiApplication app(argc, argv);
    app.setOrganizationName(QStringLiteral("tsync"));
    app.setApplicationName(QStringLiteral("tsync-panel"));
    app.setDesktopFileName(QStringLiteral("tsync-tray"));
    app.setQuitOnLastWindowClosed(false);

    QCommandLineParser parser;
    parser.setApplicationDescription(QStringLiteral("The window of the tsync tray icon."));
    parser.addHelpOption();
    QCommandLineOption at(QStringLiteral("at"), QStringLiteral("Where the icon was clicked."), QStringLiteral("x,y"));
    QCommandLineOption hidden(QStringLiteral("hidden"), QStringLiteral("Start without showing the window."));
    QCommandLineOption grab(QStringLiteral("grab"),
                            QStringLiteral("Open beside any running popup, save a picture of the window once it has answered, and exit."),
                            QStringLiteral("file"));
    QCommandLineOption page(QStringLiteral("page"), QStringLiteral("With --grab, the page to open: passwords, codes or details."),
                            QStringLiteral("name"));
    parser.addOption(at);
    parser.addOption(hidden);
    parser.addOption(grab);
    parser.addOption(page);
    parser.process(app);
    const QPoint point = parsePoint(parser.value(at));

    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.isConnected()) {
        qCritical("tsync-panel: no session bus: %s", qPrintable(bus.lastError().message()));
        return 1;
    }
    const bool grabbing = parser.isSet(grab);
    if (grabbing)
        qInstallMessageHandler(countWarnings);
    if (!grabbing && bus.interface()->isServiceRegistered(serviceName)) {
        QDBusMessage toggle = QDBusMessage::createMethodCall(
            serviceName, QStringLiteral("/Panel"), serviceName, QStringLiteral("Toggle"));
        toggle << point.x() << point.y();
        bus.call(toggle);
        return 0;
    }

    if (qEnvironmentVariableIsEmpty("QT_QUICK_CONTROLS_STYLE"))
        QQuickStyle::setStyle(QStringLiteral("org.kde.desktop"));

    tsync::Tray tray;
    QQmlApplicationEngine engine;
    engine.rootContext()->setContextProperty(QStringLiteral("tray"), &tray);
    engine.loadFromModule("Tsync.Panel", "Main");
    auto *window = engine.rootObjects().isEmpty() ? nullptr : qobject_cast<QQuickWindow *>(engine.rootObjects().first());
    if (!window)
        return 1;

    tsync::Popup popup(window);
    engine.rootContext()->setContextProperty(QStringLiteral("popup"), &popup);
    if (grabbing) {
        popup.open(point);
        // Long enough for the first State and the domain's two replies.
        QTimer::singleShot(3000, window, [window, &parser, &page]() {
            if (parser.isSet(page))
                QMetaObject::invokeMethod(window, "openPage", Q_ARG(QVariant, parser.value(page)));
        });
        QTimer::singleShot(parser.isSet(page) ? 6000 : 3000, window, [window, &parser, &grab]() {
            const bool saved = window->grabWindow().save(parser.value(grab));
            QCoreApplication::exit(saved && warnings == 0 ? 0 : 1);
        });
        return app.exec();
    }
    if (!bus.registerObject(QStringLiteral("/Panel"), &popup, QDBusConnection::ExportScriptableSlots)
        || !bus.registerService(serviceName)) {
        qCritical("tsync-panel: cannot claim %s", qPrintable(serviceName));
        return 1;
    }
    if (!parser.isSet(hidden))
        popup.open(point);
    return app.exec();
}
