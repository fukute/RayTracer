// =====================================================================
// rt_json.h — 小さな JSON 読み込み (外部ライブラリ不要)
// A tiny JSON reader with no dependencies (enough for scene files).
// =====================================================================
#pragma once
#include <map>
#include <memory>
#include <string>
#include <vector>

namespace rt {

class Json {
public:
    enum class Type { Null, Bool, Number, String, Array, Object };

    Json() = default;
    static Json parse(const std::string& text, std::string* error = nullptr);

    Type type() const { return type_; }
    bool isNull() const { return type_ == Type::Null; }
    bool isNumber() const { return type_ == Type::Number; }
    bool isString() const { return type_ == Type::String; }
    bool isArray() const { return type_ == Type::Array; }
    bool isObject() const { return type_ == Type::Object; }
    bool isBool() const { return type_ == Type::Bool; }

    double number(double fallback = 0) const { return type_ == Type::Number ? num_ : (type_ == Type::Bool ? (b_ ? 1 : 0) : fallback); }
    bool boolean(bool fallback = false) const { return type_ == Type::Bool ? b_ : fallback; }
    const std::string& string() const { return str_; }
    const std::vector<Json>& array() const { return arr_; }
    const std::vector<std::pair<std::string, Json>>& members() const { return obj_; }

    /// オブジェクトのキー (無ければ null の Json)
    const Json& operator[](const std::string& key) const;
    const Json& operator[](size_t i) const;
    bool has(const std::string& key) const { return !(*this)[key].isNull(); }
    size_t size() const { return type_ == Type::Array ? arr_.size() : obj_.size(); }

    // 便利関数 (キーが無い・型が違うときは既定値)
    double num(const std::string& key, double fallback) const;
    int integer(const std::string& key, int fallback) const { return (int)num(key, fallback); }
    bool flag(const std::string& key, bool fallback) const;
    std::string str(const std::string& key, const std::string& fallback = "") const;

    // ---- 作る・書き換える (カメラワークや動きのファイルで使う)
    static Json object() { Json j; j.type_ = Type::Object; return j; }
    static Json list() { Json j; j.type_ = Type::Array; return j; }
    static Json of(double v) { Json j; j.type_ = Type::Number; j.num_ = v; return j; }
    static Json of(bool v) { Json j; j.type_ = Type::Bool; j.b_ = v; return j; }
    static Json of(const std::string& v) { Json j; j.type_ = Type::String; j.str_ = v; return j; }
    static Json of(const char* v) { return of(std::string(v)); }
    static Json vec(double x, double y, double z) { Json j = list(); j.push(of(x)); j.push(of(y)); j.push(of(z)); return j; }
    /// オブジェクトのキーを設定 (無ければ末尾に追加。順番は保つ)
    Json& set(const std::string& key, Json v);
    /// オブジェクトのキーを消す
    void remove(const std::string& key);
    void push(Json v) { if (type_ != Type::Array) { *this = list(); } arr_.push_back(std::move(v)); }
    /// 書き換え用の参照 (オブジェクトのキーが無ければ null を追加して返す)
    Json& at(const std::string& key);
    Json& at(size_t i) { return arr_[i]; }
    std::vector<Json>& items() { return arr_; }
    /// JSON の文字列に (indent 個の空白で字下げ。0 なら 1 行)
    std::string dump(int indent = 1) const;

private:
    void dumpTo(std::string& out, int indent, int depth) const;
    friend class JsonParser;
    Type type_ = Type::Null;
    double num_ = 0;
    bool b_ = false;
    std::string str_;
    std::vector<Json> arr_;
    std::vector<std::pair<std::string, Json>> obj_;
};

}  // namespace rt
