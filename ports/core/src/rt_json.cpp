#include "rt_json.h"
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>

namespace rt {

static const Json& nullJson() { static Json j; return j; }

class JsonParser {
public:
    explicit JsonParser(const std::string& s) : s_(s) {}
    std::string error;

    bool parseValue(Json& out) {
        ws();
        if (i_ >= s_.size()) return fail("unexpected end");
        char c = s_[i_];
        if (c == '{') return parseObject(out);
        if (c == '[') return parseArray(out);
        if (c == '"') { out.type_ = Json::Type::String; return parseString(out.str_); }
        if (c == 't' && s_.compare(i_, 4, "true") == 0) { i_ += 4; out.type_ = Json::Type::Bool; out.b_ = true; return true; }
        if (c == 'f' && s_.compare(i_, 5, "false") == 0) { i_ += 5; out.type_ = Json::Type::Bool; out.b_ = false; return true; }
        if (c == 'n' && s_.compare(i_, 4, "null") == 0) { i_ += 4; out.type_ = Json::Type::Null; return true; }
        if (c == '-' || (c >= '0' && c <= '9')) return parseNumber(out);
        return fail(std::string("unexpected character '") + c + "'");
    }
    void ws() { while (i_ < s_.size() && (s_[i_] == ' ' || s_[i_] == '\n' || s_[i_] == '\r' || s_[i_] == '\t')) ++i_; }
    bool atEnd() { ws(); return i_ >= s_.size(); }

private:
    const std::string& s_;
    size_t i_ = 0;

    bool fail(const std::string& m) {
        if (error.empty()) {
            size_t line = 1;
            for (size_t k = 0; k < i_ && k < s_.size(); ++k) if (s_[k] == '\n') ++line;
            error = m + " (line " + std::to_string(line) + ")";
        }
        return false;
    }
    bool parseNumber(Json& out) {
        const char* start = s_.c_str() + i_;
        char* end = nullptr;
        double v = std::strtod(start, &end);
        if (end == start) return fail("bad number");
        i_ += (size_t)(end - start);
        out.type_ = Json::Type::Number; out.num_ = v;
        return true;
    }
    static void putUtf8(std::string& o, unsigned cp) {
        if (cp < 0x80) o += (char)cp;
        else if (cp < 0x800) { o += (char)(0xC0 | (cp >> 6)); o += (char)(0x80 | (cp & 0x3F)); }
        else if (cp < 0x10000) { o += (char)(0xE0 | (cp >> 12)); o += (char)(0x80 | ((cp >> 6) & 0x3F)); o += (char)(0x80 | (cp & 0x3F)); }
        else { o += (char)(0xF0 | (cp >> 18)); o += (char)(0x80 | ((cp >> 12) & 0x3F)); o += (char)(0x80 | ((cp >> 6) & 0x3F)); o += (char)(0x80 | (cp & 0x3F)); }
    }
    bool hex4(unsigned& v) {
        if (i_ + 4 > s_.size()) return fail("bad \\u escape");
        v = 0;
        for (int k = 0; k < 4; ++k) {
            char c = s_[i_++]; v <<= 4;
            if (c >= '0' && c <= '9') v |= (unsigned)(c - '0');
            else if (c >= 'a' && c <= 'f') v |= (unsigned)(c - 'a' + 10);
            else if (c >= 'A' && c <= 'F') v |= (unsigned)(c - 'A' + 10);
            else return fail("bad \\u escape");
        }
        return true;
    }
    bool parseString(std::string& out) {
        ++i_;  // "
        out.clear();
        while (i_ < s_.size()) {
            char c = s_[i_++];
            if (c == '"') return true;
            if (c != '\\') { out += c; continue; }
            if (i_ >= s_.size()) break;
            char e = s_[i_++];
            switch (e) {
            case '"': out += '"'; break;
            case '\\': out += '\\'; break;
            case '/': out += '/'; break;
            case 'b': out += '\b'; break;
            case 'f': out += '\f'; break;
            case 'n': out += '\n'; break;
            case 'r': out += '\r'; break;
            case 't': out += '\t'; break;
            case 'u': {
                unsigned cp;
                if (!hex4(cp)) return false;
                if (cp >= 0xD800 && cp <= 0xDBFF && i_ + 6 <= s_.size() && s_[i_] == '\\' && s_[i_ + 1] == 'u') {
                    i_ += 2;
                    unsigned lo;
                    if (!hex4(lo)) return false;
                    cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                }
                putUtf8(out, cp);
                break;
            }
            default: return fail("bad escape");
            }
        }
        return fail("unterminated string");
    }
    bool parseArray(Json& out) {
        ++i_;
        out.type_ = Json::Type::Array;
        ws();
        if (i_ < s_.size() && s_[i_] == ']') { ++i_; return true; }
        for (;;) {
            Json v;
            if (!parseValue(v)) return false;
            out.arr_.push_back(std::move(v));
            ws();
            if (i_ >= s_.size()) return fail("unterminated array");
            if (s_[i_] == ',') { ++i_; continue; }
            if (s_[i_] == ']') { ++i_; return true; }
            return fail("expected , or ]");
        }
    }
    bool parseObject(Json& out) {
        ++i_;
        out.type_ = Json::Type::Object;
        ws();
        if (i_ < s_.size() && s_[i_] == '}') { ++i_; return true; }
        for (;;) {
            ws();
            if (i_ >= s_.size() || s_[i_] != '"') return fail("expected key");
            std::string key;
            if (!parseString(key)) return false;
            ws();
            if (i_ >= s_.size() || s_[i_] != ':') return fail("expected :");
            ++i_;
            Json v;
            if (!parseValue(v)) return false;
            out.obj_.emplace_back(std::move(key), std::move(v));
            ws();
            if (i_ >= s_.size()) return fail("unterminated object");
            if (s_[i_] == ',') { ++i_; continue; }
            if (s_[i_] == '}') { ++i_; return true; }
            return fail("expected , or }");
        }
    }
};

Json Json::parse(const std::string& text, std::string* error) {
    // UTF-8 の BOM があれば飛ばす
    const bool bom = text.size() >= 3 && (unsigned char)text[0] == 0xEF && (unsigned char)text[1] == 0xBB && (unsigned char)text[2] == 0xBF;
    const std::string body = bom ? text.substr(3) : std::string();
    JsonParser p(bom ? body : text);
    Json out;
    if (!p.parseValue(out) || !p.atEnd()) {
        if (error) *error = p.error.empty() ? "trailing data" : p.error;
        return Json();
    }
    return out;
}

const Json& Json::operator[](const std::string& key) const {
    if (type_ != Type::Object) return nullJson();
    for (auto& kv : obj_) if (kv.first == key) return kv.second;
    return nullJson();
}
Json& Json::set(const std::string& key, Json v) {
    if (type_ != Type::Object) *this = object();
    for (auto& kv : obj_) if (kv.first == key) { kv.second = std::move(v); return kv.second; }
    obj_.emplace_back(key, std::move(v));
    return obj_.back().second;
}

void Json::remove(const std::string& key) {
    for (size_t i = 0; i < obj_.size(); ++i) if (obj_[i].first == key) { obj_.erase(obj_.begin() + (long)i); return; }
}

Json& Json::at(const std::string& key) {
    if (type_ != Type::Object) *this = object();
    for (auto& kv : obj_) if (kv.first == key) return kv.second;
    obj_.emplace_back(key, Json());
    return obj_.back().second;
}

static void dumpString(std::string& out, const std::string& s) {
    out.push_back('"');
    for (unsigned char c : s) {
        switch (c) {
        case '"': out += "\\\""; break;
        case '\\': out += "\\\\"; break;
        case '\n': out += "\\n"; break;
        case '\r': out += "\\r"; break;
        case '\t': out += "\\t"; break;
        default:
            if (c < 0x20) { char b[8]; std::snprintf(b, sizeof b, "\\u%04x", c); out += b; }
            else out.push_back((char)c);
        }
    }
    out.push_back('"');
}

void Json::dumpTo(std::string& out, int indent, int depth) const {
    auto nl = [&](int d) { if (indent > 0) { out.push_back('\n'); out.append((size_t)(d * indent), ' '); } };
    switch (type_) {
    case Type::Null: out += "null"; break;
    case Type::Bool: out += b_ ? "true" : "false"; break;
    case Type::Number: {
        char b[40];
        if (std::isfinite(num_) && num_ == (double)(long long)num_ && std::fabs(num_) < 1e15) std::snprintf(b, sizeof b, "%lld", (long long)num_);
        else if (std::isfinite(num_)) std::snprintf(b, sizeof b, "%.10g", num_);
        else std::snprintf(b, sizeof b, "0");
        out += b;
        break;
    }
    case Type::String: dumpString(out, str_); break;
    case Type::Array: {
        // 数だけの短い配列 (座標など) は 1 行に
        bool flat = arr_.size() <= 4;
        for (auto& v : arr_) if (!v.isNumber()) flat = false;
        out.push_back('[');
        for (size_t i = 0; i < arr_.size(); ++i) {
            if (i) out += flat || indent == 0 ? ", " : ",";
            if (!flat) nl(depth + 1);
            arr_[i].dumpTo(out, indent, depth + 1);
        }
        if (!flat && !arr_.empty()) nl(depth);
        out.push_back(']');
        break;
    }
    case Type::Object: {
        out.push_back('{');
        for (size_t i = 0; i < obj_.size(); ++i) {
            if (i) out.push_back(',');
            nl(depth + 1);
            dumpString(out, obj_[i].first);
            out += indent > 0 ? ": " : ":";
            obj_[i].second.dumpTo(out, indent, depth + 1);
        }
        if (!obj_.empty()) nl(depth);
        out.push_back('}');
        break;
    }
    }
}

std::string Json::dump(int indent) const {
    std::string out;
    dumpTo(out, indent, 0);
    return out;
}

const Json& Json::operator[](size_t i) const {
    if (type_ != Type::Array || i >= arr_.size()) return nullJson();
    return arr_[i];
}
double Json::num(const std::string& key, double fallback) const {
    const Json& v = (*this)[key];
    return v.isNumber() ? v.num_ : fallback;
}
bool Json::flag(const std::string& key, bool fallback) const {
    const Json& v = (*this)[key];
    return v.isBool() ? v.b_ : fallback;
}
std::string Json::str(const std::string& key, const std::string& fallback) const {
    const Json& v = (*this)[key];
    return v.isString() ? v.str_ : fallback;
}

}  // namespace rt
