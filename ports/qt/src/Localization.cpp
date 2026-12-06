#include "Localization.h"
#include <QCoreApplication>
#include <QFile>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLocale>
#include <QQmlEngine>
#include <QSettings>

bool JsonTranslator::load(const QString& path) {
    QFile f(path);
    if (!f.open(QIODevice::ReadOnly)) return false;
    const QJsonObject o = QJsonDocument::fromJson(f.readAll()).object();
    table_.clear();
    for (auto it = o.begin(); it != o.end(); ++it) table_.insert(it.key(), it.value().toString());
    return !table_.isEmpty();
}

QString JsonTranslator::translate(const char*, const char* sourceText, const char*, int) const {
    // 見つからなければ空を返す → Qt が元の文 (日本語) をそのまま使う
    return table_.value(QString::fromUtf8(sourceText));
}

Localization::Localization(QObject* parent) : QObject(parent) {
    english_.load(QStringLiteral(":/i18n/en.json"));
    language_ = QSettings().value(QStringLiteral("language"), QStringLiteral("system")).toString();
}

QString Localization::effective() const {
    if (language_ == QLatin1String("ja") || language_ == QLatin1String("en")) return language_;
    // システムの言語の優先順位で、日本語が先なら日本語、それ以外は英語
    for (const QString& l : QLocale::system().uiLanguages()) {
        if (l.startsWith(QLatin1String("ja"))) return QStringLiteral("ja");
        if (l.startsWith(QLatin1String("en"))) return QStringLiteral("en");
    }
    return QStringLiteral("en");
}

void Localization::apply() {
    const bool wantEnglish = effective() == QLatin1String("en");
    if (wantEnglish && !installed_) installed_ = QCoreApplication::installTranslator(&english_);
    if (!wantEnglish && installed_) { QCoreApplication::removeTranslator(&english_); installed_ = false; }
    if (engine_) engine_->retranslate();
}

void Localization::setLanguage(const QString& lang) {
    if (lang == language_) return;
    language_ = lang;
    QSettings().setValue(QStringLiteral("language"), lang);
    apply();
    emit languageChanged();
}
