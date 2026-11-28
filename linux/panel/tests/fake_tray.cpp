// A stand-in for the tray's view interface (frontends/linux-tray.md §4) on a
// private bus, answering fixed replies from a directory, which runs the popup's
// --grab on every page in turn (frontends/linux-panel.md §6).
//
// fake_tray <fixtures> <out dir> <tsync-panel>
#include <QCoreApplication>
#include <QDBusConnection>
#include <QDir>
#include <QFile>
#include <QJsonDocument>
#include <QJsonObject>
#include <QObject>
#include <QProcess>
#include <QProcessEnvironment>
#include <QTemporaryDir>

#include <cstdio>

class FakeTray : public QObject
{
    Q_OBJECT
    Q_CLASSINFO("D-Bus Interface", "org.tsync.Tray")
public:
    explicit FakeTray(const QString &fixtures)
        : m_fixtures(fixtures)
    {
    }

    /// Requests the real tray refuses (linux-tray.md §4), if any was sent.
    QStringList refused;

public Q_SLOTS:
    Q_SCRIPTABLE QString State()
    {
        return read(QStringLiteral("state.json"));
    }

    Q_SCRIPTABLE QString Ask(const QString &domain, const QString &request)
    {
        const QString action = QJsonDocument::fromJson(request.toUtf8()).object().value(QLatin1String("action")).toString();
        static const QStringList relayed = {QStringLiteral("status"), QStringLiteral("stats"), QStringLiteral("pause"),
                                            QStringLiteral("retry"), QStringLiteral("passwords_list"), QStringLiteral("totp_list")};
        if (!relayed.contains(action)) {
            refused << action;
            return QString();
        }
        return read(domain + QLatin1Char('-') + action + QStringLiteral(".json"));
    }

    Q_SCRIPTABLE QString Run(const QString &)
    {
        return QString();
    }

private:
    QString read(const QString &name)
    {
        QFile file(QDir(m_fixtures).filePath(name));
        return file.open(QIODevice::ReadOnly) ? QString::fromUtf8(file.readAll()).trimmed() : QString();
    }

    QString m_fixtures;
};

int main(int argc, char **argv)
{
    QCoreApplication app(argc, argv);
    if (argc != 4) {
        fprintf(stderr, "usage: fake_tray <fixtures> <out dir> <tsync-panel>\n");
        return 2;
    }
    FakeTray tray(QString::fromLocal8Bit(argv[1]));
    QDBusConnection bus = QDBusConnection::sessionBus();
    if (!bus.registerObject(QStringLiteral("/Tray"), &tray, QDBusConnection::ExportScriptableSlots)
        || !bus.registerService(QStringLiteral("org.tsync.Tray"))) {
        fprintf(stderr, "fake_tray: cannot claim org.tsync.Tray on the private bus\n");
        return 2;
    }

    QTemporaryDir config;
    QProcessEnvironment environment = QProcessEnvironment::systemEnvironment();
    environment.insert(QStringLiteral("QT_QPA_PLATFORM"), QStringLiteral("offscreen"));
    environment.insert(QStringLiteral("XDG_CONFIG_HOME"), config.path());

    const QString out = QString::fromLocal8Bit(argv[2]);
    const QStringList pages = {QString(), QStringLiteral("passwords"), QStringLiteral("codes"), QStringLiteral("details")};
    int failed = 0;
    int ran = 0;
    for (const QString &page : pages) {
        const QString name = page.isEmpty() ? QStringLiteral("overview") : page;
        QStringList arguments = {QStringLiteral("--grab"), QDir(out).filePath(name + QStringLiteral(".png"))};
        if (!page.isEmpty())
            arguments << QStringLiteral("--page") << page;
        QProcess panel;
        panel.setProcessEnvironment(environment);
        panel.setProcessChannelMode(QProcess::ForwardedChannels);
        panel.start(QString::fromLocal8Bit(argv[3]), arguments);
        // The popup is a child of this process, whose event loop must keep
        // answering its calls while it runs.
        while (!panel.waitForFinished(50))
            QCoreApplication::processEvents();
        const bool ok = panel.exitStatus() == QProcess::NormalExit && panel.exitCode() == 0;
        printf("%s: %s\n", qPrintable(name), ok ? "rendered without a warning" : "FAILED");
        failed += ok ? 0 : 1;
        ran++;
    }
    for (const QString &action : std::as_const(tray.refused))
        printf("asked a request the tray refuses: %s\n", qPrintable(action));
    printf("%d pages\n", ran);
    return failed == 0 && tray.refused.isEmpty() && ran == pages.size() ? 0 : 1;
}

#include "fake_tray.moc"
