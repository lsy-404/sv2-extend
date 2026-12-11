#include "render_project.h"
#include "windows/vendor/json.hpp"
#include <algorithm>
#include <cstdint>
#include <cstring>
#include <cstdio>
#include <vector>
#include <filesystem>
#include <fstream>
#include <map>
#include <string>
#ifdef _WIN32
#include <windows.h>
#include <objbase.h>
#else
#include <stdio.h>
#include <uuid/uuid.h>
#endif

namespace {
namespace fs = std::filesystem;
using nlohmann::json;

json failure(const char *code) {
    return {{"ok",false},{"error",{{"code",code}}}};
}

std::string uuid() {
#ifdef _WIN32
    GUID value;
    wchar_t text[39];
    if (FAILED(CoCreateGuid(&value)) || !StringFromGUID2(value, text, 39)) throw std::runtime_error("uuid");
    std::string result(text + 1, text + 37);
    std::transform(result.begin(), result.end(), result.begin(), [](unsigned char c){ return std::tolower(c); });
    return result;
#else
    uuid_t value;
    char text[37];
    uuid_generate_random(value);
    uuid_unparse_lower(value, text);
    return text;
#endif
}

bool localFile(const std::string &text, fs::path &path) {
    if (text.empty() || text.size() > 4096 || text.find('\0') != std::string::npos) return false;
    path = fs::u8path(text);
    path.make_preferred();
    if (!path.is_absolute() || path.lexically_normal() != path) return false;
#ifdef _WIN32
    const auto root = path.root_name().native();
    if (root.size()!=2 || root[1]!=L':' || !iswalpha(root[0])) return false;
    fs::path current = path.root_path();
    for (const auto &part : path.relative_path()) {
        const auto &name = part.native();
        if (name.empty() || name.back()==L'.' || name.back()==L' ' ||
            name.find_first_of(L"<>:\"|?*")!=std::wstring::npos) return false;
        current /= part;
        if (GetFileAttributesW(current.c_str()) & FILE_ATTRIBUTE_REPARSE_POINT) return false;
    }
#else
    if (fs::is_symlink(path) || fs::is_symlink(path.parent_path())) return false;
#endif
    return fs::is_regular_file(path);
}

double duration(const fs::path &path) {
    unsigned char header[44];
    if (!std::ifstream(path, std::ios::binary).read(reinterpret_cast<char*>(header), sizeof header) ||
        std::memcmp(header, "RIFF", 4) || std::memcmp(header+8, "WAVEfmt ", 8) || std::memcmp(header+36, "data", 4)) return 0;
    auto word = [&](int i){ return header[i] | (header[i+1]<<8); };
    auto dword = [&](int i){ return uint32_t(word(i)) | (uint32_t(word(i+2))<<16); };
    const auto bytes = dword(40), rate = dword(24);
    const int channels = word(22);
    if (dword(16)!=16 || word(20)!=3 || word(34)!=32 || channels<1 || channels>2 ||
        rate<8000 || rate>192000 || bytes%(channels*4) || fs::file_size(path)!=44ull+bytes) return 0;
    return double(bytes)/(4*channels*rate);
}

json instrumental(const json &source, const fs::path &audio, double seconds, size_t order) {
    const auto group = uuid();
    return {
        {"name",source.value("name","") + " (Remote)"},{"dispOrder",order},
        {"dispColor",source.value("dispColor","ff4794cb")},{"renderEnabled",true},
        {"mixer",source.at("mixer")},{"groups",json::array()},
        {"mainGroup",{{"uuid",group},{"name",""},{"notes",json::array()},
                      {"parameters",json::object()},{"vocalModes",json::object()},{"pitchControls",json::array()}}},
        {"mainRef",{{"uuid",uuid()},{"groupID",group},{"isInstrumental",true},
                    {"audio",{{"filename",audio.u8string()},{"duration",seconds}}},
                    {"blickOffset",0},{"blickAbsoluteBegin",0},{"blickAbsoluteEnd",-1},
                    {"pitchOffset",0},{"mute",false},{"voice",json::object()},{"database",json::object()},{"dictionary",""}}}
    };
}

json publish(const fs::path &source, const std::string &bytes) {
    auto parent = source.parent_path();
    auto temporary = parent / (".remote-" + uuid() + ".tmp");
    struct Cleanup {
        fs::path path;
        ~Cleanup() { std::error_code ec; fs::remove(path,ec); }
    } cleanup{temporary};
    std::ofstream output(temporary, std::ios::binary);
    output.write(bytes.data(),bytes.size());
    output.close();
    if (!output) return failure("PROJECT_WRITE_FAILED");
    for (int i = 1; i <= 999; ++i) {
        auto name = source.stem().u8string() + " (Remote)" + (i==1 ? "" : " " + std::to_string(i)) + ".svp";
        auto target = parent / fs::u8path(name);
#ifdef _WIN32
        if (!MoveFileW(temporary.c_str(),target.c_str())) {
            const auto error = GetLastError();
            if (error==ERROR_ALREADY_EXISTS || error==ERROR_FILE_EXISTS) continue;
#else
        if (renamex_np(temporary.c_str(),target.c_str(),RENAME_EXCL)!=0) {
            if (errno==EEXIST) continue;
#endif
            return failure("PROJECT_WRITE_FAILED");
        }
        return {{"ok",true},{"result",{{"path",target.u8string()}}}};
    }
    return failure("PROJECT_NAME_IN_USE");
}

std::string notesKey(const json &track, const std::map<std::string,const json*> &library) {
    std::vector<std::string> rows;
    auto append = [&](const json &ref, const json &group) {
        const auto offset = ref.value("blickOffset",int64_t(0));
        const auto shift = ref.value("pitchOffset",0);
        for (const auto &note : group.at("notes")) {
            const auto lyrics = note.value("lyrics","");
            rows.push_back(std::to_string(offset + note.at("onset").get<int64_t>()) + ":" +
                std::to_string(note.at("duration").get<int64_t>()) + ":" +
                std::to_string(shift + note.at("pitch").get<int>()) + ":" +
                std::to_string(lyrics.size()) + ":" + lyrics + note.value("phonemes",""));
        }
    };
    append(track.at("mainRef"),track.at("mainGroup"));
    for (const auto &ref : track.at("groups")) {
        if (!ref.value("isInstrumental",false)) append(ref,*library.at(ref.at("groupID").get<std::string>()));
    }
    std::sort(rows.begin(),rows.end());
    uint64_t hash = 0xcbf29ce484222325ULL;
    for (const auto &row : rows) {
        for (unsigned char c : row) hash = (hash ^ c) * 0x100000001b3ULL;
        hash *= 0x100000001b3ULL;
    }
    char text[17];
    std::snprintf(text,sizeof text,"%016llx",static_cast<unsigned long long>(hash));
    return text;
}

json save(const json &args) {
    fs::path source;
    if (!localFile(args.at("project").get<std::string>(),source)) return failure("PROJECT_NOT_SAVED");
    auto extension = source.extension().u8string();
    std::transform(extension.begin(),extension.end(),extension.begin(),[](unsigned char c){return std::tolower(c);});
    const auto &requested = args.at("tracks");
    if (extension!=".svp" || !requested.is_array() || requested.empty() || requested.size()>1024) return failure("INVALID_ARGUMENT");
    const auto size = fs::file_size(source);
    if (!size || size>64*1024*1024) return failure("INVALID_PROJECT_SIZE");
    std::string bytes(size,'\0');
    if (!std::ifstream(source,std::ios::binary).read(bytes.data(),size)) return failure("PROJECT_READ_FAILED");
    const auto length = bytes.find_last_not_of('\0') + 1;
    auto project = json::parse(bytes.begin(),bytes.begin()+length);
    auto &tracks = project.at("tracks");
    if (!tracks.is_array()) return failure("INVALID_PROJECT");
    auto cache = source;
    cache.replace_extension(".remote-render");
    const auto &tempo = project.at("time").at("tempo");
    const auto &marks = args.at("tempo");
    if (tempo.size()!=marks.size()) return failure("SAVE_CURRENT_PROJECT");
    for (size_t i=0; i<tempo.size(); ++i) {
        if (tempo[i].at("position")!=marks.at(i).at(0) ||
            std::abs(tempo[i].at("bpm").get<double>() - marks[i].at(1).get<double>())>0.00001)
            return failure("SAVE_CURRENT_PROJECT");
    }
    std::map<std::string,const json*> library;
    for (const auto &group : project.at("library")) library.emplace(group.at("uuid").get<std::string>(),&group);
    struct Mix { fs::path path; std::string notes; };
    std::map<std::string,Mix> byGroup;
    for (const auto &item : requested) {
        fs::path audio;
        if (!localFile(item.at("path").get<std::string>(),audio) || audio.parent_path()!=cache || audio.extension()!=".wav" ||
            !byGroup.emplace(item.at("groupID").get<std::string>(),Mix{audio,item.at("notes").get<std::string>()}).second) return failure("INVALID_MIX");
    }
    auto extra = json::array();
    for (auto &track : tracks) {
        auto &ref = track.at("mainRef");
        if (ref.value("isInstrumental",false)) continue;
        auto it = byGroup.find(ref.at("groupID").get<std::string>());
        if (it==byGroup.end()) continue;
        if (notesKey(track,library)!=it->second.notes) return failure("SAVE_CURRENT_PROJECT");
        const auto seconds = duration(it->second.path);
        if (!(seconds>0)) return failure("INVALID_MIX");
        extra.push_back(instrumental(track,it->second.path,seconds,tracks.size()+extra.size()));
        track.at("mixer")["mute"] = true;
        byGroup.erase(it);
    }
    if (!byGroup.empty()) return failure("SAVE_CURRENT_PROJECT");
    tracks.insert(tracks.end(),extra.begin(),extra.end());
    project["uuid"] = uuid();
    return publish(source,project.dump()+bytes.substr(length));
}
}

#ifdef _WIN32
json loader_render_project(const json &arguments) {
    try { return save(arguments); }
    catch (const std::exception &) { return failure("INVALID_PROJECT"); }
}
#else
extern "C" void loader_render_project(const char *arguments, void (*complete)(const char *, size_t, void *), void *context) {
    std::string response;
    try { response = save(json::parse(arguments)).dump(); }
    catch (const std::exception &) { response = failure("INVALID_PROJECT").dump(); }
    complete(response.data(),response.size(),context);
}
#endif
