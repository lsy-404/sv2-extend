#pragma once
#include "plugin_install.h"
#include <algorithm>
#include <set>
#include <string>
#include <vector>

namespace plugin_scripts {
namespace fs = std::filesystem;
constexpr const char *marker = "-- SV2 Extend managed plugin script\n";

inline std::string literal(const std::string &value) {
 std::string out = "\"";
 for (unsigned char c : value) {
  char digits[5]; snprintf(digits, sizeof digits, "\\%03u", unsigned(c)); out += digits;
 }
 return out + "\"";
}
inline bool owned(const fs::path &file) {
 std::vector<unsigned char> bytes;
 return plugin_install::read_file(file, 1024 * 1024, bytes) &&
        bytes.size() >= strlen(marker) && std::equal(marker, marker + strlen(marker), bytes.begin());
}
inline bool publish(const fs::path &target, const std::string &content) {
 if (!plugin_install::missing(target) && !owned(target)) return false;
 auto temp = target.parent_path() / fs::u8path(".sv2-script-" + plugin_install::random_tag());
 if (!plugin_install::write_file(temp, content.data(), content.size())) return false;
 bool ok = MoveFileExW(plugin_install::native_path(temp).c_str(), plugin_install::native_path(target).c_str(),
                       MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) != FALSE;
 if (!ok) DeleteFileW(plugin_install::native_path(temp).c_str());
 return ok;
}
inline bool sync(const fs::path &profile, const fs::path &data) {
 try {
  auto scripts = data / L"Roaming" / L"Dreamtonics" / L"Synthesizer V Studio 2" / L"scripts";
  auto modules = data / L"Local" / L"SV2Extend" / L"EditorLua";
  auto scripts_handle = plugin_install::directory(scripts), modules_handle = plugin_install::directory(modules);
  if (!scripts_handle || !modules_handle) return false;
  auto plugins = profile / L"plugins";
  std::vector<fs::path> folders;
  if (!plugin_install::missing(plugins)) {
   auto held = plugin_install::directory(plugins); if (!held) return false;
   for (const auto &entry : fs::directory_iterator(plugins)) folders.push_back(entry.path());
  }
  std::sort(folders.begin(), folders.end());
  std::set<std::wstring> wanted; size_t index = 0;
  std::string startup = std::string(marker);
  for (const auto &folder : folders) {
   auto held = plugin_install::directory(folder); if (!held) continue;
   auto definition = plugin_install::read_json(folder / L"plugin.json", plugin_install::manifest_limit);
   package_model::Manifest manifest;
   if (!package_model::parse(definition, manifest).empty() || !manifest.enabled ||
       !plugin_install::id_allowed(manifest.id) || !sve_archive::equal(folder.filename().native(), fs::u8path(manifest.id).native())) continue;
   auto base = std::string("/plugins/") + manifest.id;
   auto runtime = folder / L"runtime";
   if (!plugin_install::missing(runtime)) {
    auto runtime_handle = plugin_install::directory(runtime); std::vector<unsigned char> bytes;
    if (runtime_handle && plugin_install::read_file(runtime / L"startup.lua", 1024 * 1024, bytes)) {
     startup += "do local ok,err=pcall(dofile,assert(os.getenv('OPEN_SV2_LOADER_DATA_DIR')).." + literal(base + "/runtime/startup.lua") + "); if not ok then print(err) end end\n";
    }
   }
   auto source = folder / L"scripts";
   if (plugin_install::missing(source)) continue;
   auto source_handle = plugin_install::directory(source); if (!source_handle) continue;
   std::vector<fs::path> entries;
   for (const auto &entry : fs::directory_iterator(source)) entries.push_back(entry.path());
   std::sort(entries.begin(), entries.end());
   for (const auto &entry : entries) {
    auto filename = entry.filename();
    if (!sve_archive::equal(filename.extension().native(), L".lua")) continue;
    std::vector<unsigned char> bytes;
    if (!plugin_install::read_file(entry, 1024 * 1024, bytes)) continue;
    auto relative = base + "/scripts/" + filename.u8string();
    auto name = std::string("opensv2-plugin-") + std::to_string(index++) + ".lua";
    auto target = scripts / fs::u8path(name); wanted.insert(target.filename().wstring());
    auto content = std::string(marker) + "dofile(assert(os.getenv('OPEN_SV2_LOADER_DATA_DIR')).." + literal(relative) + ")\n";
    if (!publish(target, content)) return false;
   }
  }
  if (!publish(modules / L"plugin-startup.lua", startup)) return false;
  for (const auto &entry : fs::directory_iterator(scripts)) {
   auto name = entry.path().filename().wstring();
   if (name.rfind(L"opensv2-plugin-", 0) == 0 && !wanted.count(name) && owned(entry.path()) &&
       !DeleteFileW(plugin_install::native_path(entry.path()).c_str())) return false;
  }
  return true;
 } catch (const std::exception &) { return false; }
}
}
