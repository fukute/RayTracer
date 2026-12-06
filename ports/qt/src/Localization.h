// =====================================================================
// Localization.h — 画面の言語 (日本語 / English) の切り替え
// The app is written with Japanese source strings (qsTr / tr). English comes from
// i18n/en.json (Japanese → English), the same idea as the macOS version.
// Switching the language re-translates the UI immediately (QQmlEngine::retranslate).
// =====================================================================
#pragma once
#include <QHash>
#include <QObject>
#include <QTranslator>

class QQmlEngine;

/// en.json の表で訳す QTranslator (Qt の .qm ファイルを使わない簡単な方式)
class JsonTranslator : public QTranslator {
public:
    bool load(const QString& path);
    QString translate(const char* context, const char* sourceText, const char* disambiguation = nullptr, int n = -1) const override;
    bool isEmpty() const override { return table_.isEmpty(); }
private:
    QHash<QString, QString> table_;
};

class Localization : public QObject {
    Q_OBJECT
    /// "system" / "ja" / "en"
    Q_PROPERTY(QString language READ language WRITE setLanguage NOTIFY languageChanged)
    /// 今の表示言語 ("ja" / "en")
    Q_PROPERTY(QString effective READ effective NOTIFY languageChanged)
public:
    explicit Localization(QObject* parent = nullptr);
    void setEngine(QQmlEngine* e) { engine_ = e; }
    QString language() const { return language_; }
    QString effective() const;
    void setLanguage(const QString& lang);
    /// 起動時に、保存されている設定を当てる
    void apply();
signals:
    void languageChanged();
private:
    QString language_;
    JsonTranslator english_;
    bool installed_ = false;
    QQmlEngine* engine_ = nullptr;
};
