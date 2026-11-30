// The popup's only way to tsync: the tray's org.tsync.Tray object
// (frontends/linux-panel.md §2). Every call is asynchronous and answers its
// callback on the event loop.
#pragma once

#include <QJSValue>
#include <QObject>
#include <QString>
#include <QVariantList>

namespace tsync {

class Tray : public QObject
{
    Q_OBJECT
public:
    using QObject::QObject;

    /// done(state, error): the tray's menu and its domains, as JSON text.
    Q_INVOKABLE void state(const QJSValue &done);
    /// done(reply, error): the owner's reply as JSON text, empty for no answer.
    Q_INVOKABLE void ask(const QString &domain, const QString &request, const QJSValue &done);
    /// done(problem, error): an action of the menu model's JSON form; the
    /// problem is empty once it is done.
    Q_INVOKABLE void run(const QString &action, const QJSValue &done);
    /// Text that is not a secret: a username, a report.
    Q_INVOKABLE void copyText(const QString &text);

private:
    void call(const QString &method, const QVariantList &arguments, QJSValue done);
};

}
