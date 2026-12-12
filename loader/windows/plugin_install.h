#pragma once
#include "sve_archive.h"
#include "startup_policy.h"
#include "../packages/package_model.h"

namespace plugin_install {
namespace fs = std::filesystem;
using json = nlohmann::json;
using plugin_storage::Handle;
using plugin_storage::native_path;
constexpr auto platform = "windows-x86_64";
constexpr size_t manifest_limit = 65536;
constexpr size_t package_limit = 32;

inline bool missing(const fs::path &path) {
 if (GetFileAttributesW(native_path(path).c_str()) != INVALID_FILE_ATTRIBUTES) return false;
 auto error = GetLastError();
 return error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND;
}

inline Handle directory(const fs::path &path, bool create = false) {
 auto name = native_path(path);
 if (create && !CreateDirectoryW(name.c_str(), nullptr) && GetLastError() != ERROR_ALREADY_EXISTS) return {};
 Handle result(CreateFileW(name.c_str(), FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE,
                          nullptr, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS, nullptr));
 BY_HANDLE_FILE_INFORMATION info{};
 if (!result || !plugin_storage::info(result.value, info, true)) return {};
 return result;
}

inline bool read_file(const fs::path &path, size_t limit, std::vector<unsigned char> &data) {
 Handle file(CreateFileW(native_path(path).c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr,
                        OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_SEQUENTIAL_SCAN, nullptr));
 BY_HANDLE_FILE_INFORMATION info{};
 if (!file || GetFileType(file.value) != FILE_TYPE_DISK || !GetFileInformationByHandle(file.value, &info) ||
     (info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) || info.nNumberOfLinks != 1 ||
     info.nFileSizeHigh || info.nFileSizeLow > limit) return false;
 data.resize(info.nFileSizeLow);
 DWORD read = 0;
 return ReadFile(file.value, data.data(), DWORD(data.size()), &read, nullptr) && read == data.size();
}

inline bool write_file(const fs::path &path, const void *data, size_t size) {
 Handle file(CreateFileW(native_path(path).c_str(), GENERIC_WRITE, 0, nullptr,
                        CREATE_NEW, FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
 DWORD written = 0;
 return file && (!size || (WriteFile(file.value, data, DWORD(size), &written, nullptr) && written == size)) &&
        FlushFileBuffers(file.value);
}

inline json read_json(const fs::path &path, size_t limit) {
 std::vector<unsigned char> data;
 if (!read_file(path, limit, data)) return nullptr;
 return json::parse(data, nullptr, false);
}

inline bool move(const fs::path &source, const fs::path &destination) {
 return MoveFileExW(native_path(source).c_str(), native_path(destination).c_str(), MOVEFILE_WRITE_THROUGH) != FALSE;
}

inline std::string hex(const unsigned char *bytes, size_t length) {
 static constexpr char digits[] = "0123456789abcdef";
 std::string result;
 result.reserve(length * 2);
 for (size_t i = 0; i < length; ++i) {
  result += digits[bytes[i] >> 4];
  result += digits[bytes[i] & 15];
 }
 return result;
}

inline std::string random_tag() {
 std::array<unsigned char, 16> bytes{};
 if (BCryptGenRandom(nullptr, bytes.data(), ULONG(bytes.size()), BCRYPT_USE_SYSTEM_PREFERRED_RNG) < 0) return {};
 return hex(bytes.data(), bytes.size());
}

inline std::string sha256(std::vector<unsigned char> &bytes) {
 BCRYPT_ALG_HANDLE algorithm = nullptr;
 if (BCryptOpenAlgorithmProvider(&algorithm, BCRYPT_SHA256_ALGORITHM, nullptr, 0) < 0) return {};
 BCRYPT_HASH_HANDLE hash = nullptr;
 std::array<unsigned char, 32> digest{};
 bool success = BCryptCreateHash(algorithm, &hash, nullptr, 0, nullptr, 0, 0) >= 0 &&
                BCryptHashData(hash, bytes.data(), ULONG(bytes.size()), 0) >= 0 &&
                BCryptFinishHash(hash, digest.data(), ULONG(digest.size()), 0) >= 0;
 if (hash) BCryptDestroyHash(hash);
 BCryptCloseAlgorithmProvider(algorithm, 0);
 return success ? hex(digest.data(), digest.size()) : std::string();
}

struct TemporaryDirectory {
 fs::path path;
 explicit TemporaryDirectory(const fs::path &candidate) {
  if (CreateDirectoryW(native_path(candidate).c_str(), nullptr)) path = candidate;
 }
 ~TemporaryDirectory() {
  if (path.empty()) return;
  std::error_code ignored;
  fs::remove_all(native_path(path), ignored);
 }
};

inline bool id_allowed(const std::string &id) {
 if (!plugin_storage::component(id.c_str(), 96, true) || id.size() != strlen(id.c_str())) return false;
 auto path = sve_archive::relative_path(id);
 if (path.empty()) return false;
 for (const auto *builtin : {L"opensv2.extend", L"opensv2.loader", L"opensv2.lua-extend", L"opensv2.javascript-extend", L"opensv2.mcp"})
  if (sve_archive::equal(path.native(), builtin)) return false;
 return true;
}

inline bool module_content(const unsigned char *data, size_t size, bool javascript) {
 if (!size || size > 1024 * 1024 || std::find(data, data + size, 0) != data + size) return false;
 if (javascript && std::any_of(data, data + size, [](unsigned char c) { return c >= 128; })) return false;
 return MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, reinterpret_cast<const char *>(data), int(size), nullptr, 0) > 0;
}

inline bool pe64(const unsigned char *data, size_t size, bool library) {
 if (size < sizeof(IMAGE_DOS_HEADER) || sve_archive::u16(data) != IMAGE_DOS_SIGNATURE) return false;
 size_t offset = sve_archive::u32(data + offsetof(IMAGE_DOS_HEADER, e_lfanew));
 if (offset < sizeof(IMAGE_DOS_HEADER) || offset > size || size - offset < sizeof(IMAGE_NT_HEADERS64)) return false;
 const auto *header = data + offset;
 auto optional_size = sve_archive::u16(header + offsetof(IMAGE_NT_HEADERS64, FileHeader.SizeOfOptionalHeader));
 auto flags = sve_archive::u16(header + offsetof(IMAGE_NT_HEADERS64, FileHeader.Characteristics));
 return sve_archive::u32(header) == IMAGE_NT_SIGNATURE &&
        sve_archive::u16(header + offsetof(IMAGE_NT_HEADERS64, FileHeader.Machine)) == IMAGE_FILE_MACHINE_AMD64 &&
        optional_size >= sizeof(IMAGE_OPTIONAL_HEADER64) && optional_size <= size - offset - offsetof(IMAGE_NT_HEADERS64, OptionalHeader) &&
        sve_archive::u16(header + offsetof(IMAGE_NT_HEADERS64, OptionalHeader)) == IMAGE_NT_OPTIONAL_HDR64_MAGIC &&
        (flags & IMAGE_FILE_EXECUTABLE_IMAGE) && bool(flags & IMAGE_FILE_DLL) == library;
}

struct Package {
 std::vector<unsigned char> bytes;
 std::vector<sve_archive::Entry> entries;
 json definition;
 package_model::Manifest manifest;
 std::string guard;

 const sve_archive::Entry *file(const fs::path &path) const {
  if (path.empty()) return nullptr;
  for (const auto &entry : entries) if (!entry.directory && entry.path == path) return &entry;
  return nullptr;
 }
 bool executable(const json &value, const wchar_t *extension, bool library) const {
  if (!value.is_string()) return false;
  auto path = sve_archive::relative_path(value.get_ref<const std::string &>());
  auto entry = file(path);
  return entry && path.extension() == extension && pe64(bytes.data() + entry->offset, entry->size, library);
 }
 bool parse() {
  if (!sve_archive::read(bytes, entries)) return false;
  auto entry = file(L"plugin.json");
  if (!entry || entry->size > manifest_limit) return false;
  auto start = bytes.data() + entry->offset;
  definition = json::parse(start, start + entry->size, nullptr, false);
  if (!package_model::parse(definition, manifest).empty() || (manifest.script_module.empty() && !id_allowed(manifest.id)) ||
      !definition.contains("name") || !definition.contains("version") ||
      !package_model::satisfies(manifest.loader, package_model::loader_version) ||
      (definition.contains("loaderAPI") && (!definition["loaderAPI"].is_number_integer() || definition["loaderAPI"] != 1))) return false;
  if (!manifest.script_module.empty()) {
   if (!manifest.enabled) return false;
   auto module = file(sve_archive::relative_path(manifest.script_module));
   if (!module || !module_content(bytes.data() + module->offset, module->size, manifest.id == "opensv2.javascript-extend")) return false;
   for (const auto &item : entries) {
    if (item.directory ? (manifest.id != "opensv2.lua-extend" || item.path != L"lua") :
        (item.path != L"plugin.json" && item.path != L"LICENSE.txt" && item.path != module->path)) return false;
   }
   return true;
  }
  if (!manifest.native) return false;
  const auto &libraries = definition["nativeLibraries"];
  if (!libraries.is_object() || !libraries.contains(platform) || !executable(libraries[platform], L".dll", true)) return false;
  if (definition.contains("nativeHelpers")) {
   const auto &helpers = definition["nativeHelpers"];
   if (!helpers.is_object()) return false;
   auto selected = helpers.find(platform);
   if (selected != helpers.end()) {
    if (!selected->is_array() || selected->size() > 8) return false;
    std::set<std::string> seen;
    for (const auto &value : *selected)
     if (!executable(value, L".exe", false) || !seen.insert(value.get<std::string>()).second) return false;
   }
  }
  if (definition.contains("startupGuard")) {
   const auto &guards = definition["startupGuard"];
   if (!guards.is_object()) return false;
   auto selected = guards.find(platform);
   if (selected != guards.end()) {
    if (!selected->is_string()) return false;
    guard = selected->get<std::string>();
    if (!plugin_storage::component(guard.c_str(), 128, false) || guard.size() != strlen(guard.c_str()) ||
        !std::isalnum(static_cast<unsigned char>(guard.front()))) return false;
   }
  }
  return true;
 }
};

inline bool installed_module(const fs::path &folder, const package_model::Manifest &manifest, std::string &source) {
 try {
  if (manifest.script_module.empty() || !package_model::satisfies(manifest.loader, package_model::loader_version)) return false;
  auto held = directory(folder); if (!held) return false;
  bool lua = manifest.id == "opensv2.lua-extend", found = false;
  for (const auto &item : fs::directory_iterator(folder)) {
   auto name = item.path().filename().wstring();
   if (name == L"plugin.json" || name == L"LICENSE.txt") {
    std::vector<unsigned char> contents;
    if (!read_file(item.path(), name == L"plugin.json" ? manifest_limit : sve_archive::file_limit, contents)) return false;
   } else if (lua && name == L"lua") {
    auto sub = directory(item.path()); if (!sub) return false;
    for (const auto &child : fs::directory_iterator(item.path())) {
     if (child.path().filename() != L"sv2_extend.lua" || found) return false;
     std::vector<unsigned char> contents;
     if (!read_file(child.path(), 1024 * 1024, contents) || !module_content(contents.data(), contents.size(), false)) return false;
     source.assign(contents.begin(), contents.end()); found = true;
    }
   } else if (!lua && name == L"sv2_extend.js" && !found) {
    std::vector<unsigned char> contents;
    if (!read_file(item.path(), 1024 * 1024, contents) || !module_content(contents.data(), contents.size(), true)) return false;
    source.assign(contents.begin(), contents.end()); found = true;
   } else return false;
  }
  return found;
 } catch (const std::exception &) { return false; }
}

inline bool load_module(const fs::path &root, const char *id, std::string &source, std::string &version) {
 auto plugins = root / L"plugins"; auto held = directory(plugins);
 if (!held) return false;
 auto folder = plugins / fs::u8path(id); auto definition = read_json(folder / L"plugin.json", manifest_limit);
 package_model::Manifest manifest;
 if (!package_model::parse(definition, manifest).empty() || manifest.id != id || !manifest.enabled || !installed_module(folder, manifest, source)) return false;
 version = manifest.version; return true;
}

inline bool publish_module(const fs::path &target, const std::string &source) {
 auto parent = directory(target.parent_path()); if (!parent) return false;
 std::vector<unsigned char> previous;
 if (!read_file(target, 1024 * 1024, previous)) return false;
 if (source.size() == previous.size() && !memcmp(source.data(), previous.data(), source.size())) return true;
 auto temp = target.parent_path() / fs::u8path(".sv2-module-" + random_tag());
 if (!write_file(temp, source.data(), source.size())) return false;
 bool ok = MoveFileExW(native_path(temp).c_str(), native_path(target).c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) != FALSE;
 if (!ok) DeleteFileW(native_path(temp).c_str());
 return ok;
}

struct Installed {
 json definition = nullptr;
 size_t count = 0;
 bool valid = true;
};

inline Installed installed(const fs::path &plugins, const std::string &id) {
 Installed result;
 if (missing(plugins)) return result;
 auto held = directory(plugins);
 if (!held) { result.valid = false; return result; }
 auto expected = fs::u8path(id).wstring();
 for (const auto &item : fs::directory_iterator(plugins)) {
  auto name = item.path().filename().wstring();
  bool named = sve_archive::equal(name, expected);
  auto folder = directory(item.path());
  auto definition = folder ? read_json(item.path() / L"plugin.json", manifest_limit) : json();
  package_model::Manifest info;
  bool valid = package_model::parse(definition, info).empty();
  if (valid) ++result.count;
  if (!named && (!valid || !sve_archive::equal(fs::u8path(info.id).native(), expected))) continue;
  std::string source;
  if (valid && !info.script_module.empty() && !installed_module(item.path(), info, source)) valid = false;
  if (!valid || info.id != id || name != expected || !result.definition.is_null()) { result.valid = false; return result; }
  result.definition = std::move(definition);
 }
 return result;
}

inline json desired_definition(const Package &package, const json &previous) {
 auto result = package.definition;
 if (previous.is_object() && (previous.contains("enabled") || !package.manifest.enabled))
  result["enabled"] = previous.value("enabled", true);
 return result;
}

struct Intent {
 Package package;
 std::string tag;
 json previous;
 bool read(const fs::path &folder) {
  auto held = directory(folder);
  if (!held) return false;
  auto record = read_json(folder / L"install.json", 2 * manifest_limit);
  if (!record.is_object() || !record.contains("previous") || !record.contains("tag") || !record["tag"].is_string() ||
      !record.contains("sha256") || !record["sha256"].is_string()) return false;
  tag = record.value("tag", std::string());
  if (tag.size() != 32 || tag.find_first_not_of("0123456789abcdef") != tag.npos) return false;
  auto fingerprint = record.value("sha256", std::string());
  if (fingerprint.size() != 64 || !read_file(folder / L"package.sve", sve_archive::archive_limit, package.bytes) ||
      sha256(package.bytes) != fingerprint || !package.parse() || folder.filename().wstring() != fs::u8path(package.manifest.id).native()) return false;
  previous = record["previous"];
  if (previous.is_null()) return true;
  package_model::Manifest old;
  package_model::Version old_version, new_version;
  return package_model::parse(previous, old).empty() && old.id == package.manifest.id && old.native == package.manifest.native && old.script_module == package.manifest.script_module &&
         package_model::parse_version(old.version, old_version) && package_model::parse_version(package.manifest.version, new_version) && old_version < new_version;
 }
 fs::path backup(const fs::path &root) const { return root / L"plugin-backups" / fs::u8path(package.manifest.id + "-" + tag); }
};

inline const char *queue(const fs::path &root, Package &package) {
 auto pending = root / L"plugin-pending";
 auto staging = root / L"plugin-staging";
 auto profile = directory(root);
 if (!profile) return "storage";
 auto pending_directory = directory(pending, true), staging_directory = directory(staging, true);
 if (!pending_directory || !staging_directory) return "storage";
 auto target = pending / fs::u8path(package.manifest.id);
 if (!missing(target)) return "pending";
 auto old = installed(root / L"plugins", package.manifest.id);
 if (!old.valid) return "conflict";
 if (old.definition.is_object()) {
  package_model::Manifest info;
  package_model::Version old_version, new_version;
  if (!package_model::parse(old.definition, info).empty() || info.native != package.manifest.native || info.script_module != package.manifest.script_module) return "conflict";
  if (!package_model::parse_version(info.version, old_version) || !package_model::parse_version(package.manifest.version, new_version) ||
      !(old_version < new_version)) return "version";
 } else {
  for (const auto &item : fs::directory_iterator(pending)) {
   auto held = directory(item.path());
   if (held) {
    auto record = read_json(item.path() / L"install.json", 2 * manifest_limit);
    if (record.is_object() && record.contains("previous") && record["previous"].is_null()) ++old.count;
   }
  }
  if (old.count >= package_limit) return "limit";
 }
 auto tag = random_tag(), fingerprint = sha256(package.bytes);
 if (tag.empty() || fingerprint.empty()) return "storage";
 TemporaryDirectory stage(staging / fs::u8path(tag));
 if (stage.path.empty()) return "storage";
 auto record = json{{"previous", old.definition}, {"tag", tag}, {"sha256", fingerprint}}.dump();
 if (!write_file(stage.path / L"install.json", record.data(), record.size()) ||
     !write_file(stage.path / L"package.sve", package.bytes.data(), package.bytes.size()) ||
     !move(stage.path, target)) return "storage";
 stage.path.clear();
 return nullptr;
}

enum class State { conflict, ready, backed_up, complete };

inline State state(const fs::path &root, const Intent &intent) {
 auto old = installed(root / L"plugins", intent.package.manifest.id);
 if (!old.valid) return State::conflict;
 auto backup = intent.backup(root);
 bool empty = missing(backup);
 bool saved = false;
 if (!empty && !intent.previous.is_null()) {
  auto backup_parent = directory(backup.parent_path()), held = backup_parent ? directory(backup) : Handle();
  saved = held && read_json(backup / L"plugin.json", manifest_limit) == intent.previous;
 }
 if (old.definition == desired_definition(intent.package, intent.previous) && (intent.previous.is_null() ? empty : saved))
  return State::complete;
 if (old.definition == intent.previous && empty && (!intent.previous.is_null() || old.count < package_limit)) return State::ready;
 if (old.definition.is_null() && saved) return State::backed_up;
 return State::conflict;
}

template<class Visit>
inline bool visit_pending(const fs::path &root, Visit visit) {
 auto pending = root / L"plugin-pending";
 if (missing(pending)) return true;
 auto profile = directory(root), held = profile ? directory(pending) : Handle();
 if (!held) return false;
 std::vector<fs::path> items;
 for (const auto &item : fs::directory_iterator(pending)) items.push_back(item.path());
 bool success = true;
 for (const auto &item : items) if (!visit(item)) success = false;
 return success;
}

inline bool prepare_startup(const fs::path &root, startup_policy::Service &policy) {
 try {
  return visit_pending(root, [&](const fs::path &folder) {
   Intent intent;
   if (!intent.read(folder) || intent.package.guard.empty() || !desired_definition(intent.package, intent.previous).value("enabled", true)) return true;
   auto current = state(root, intent);
   if (current != State::ready && current != State::backed_up) return true;
   return policy.set(intent.package.manifest.id.c_str(), intent.package.guard.c_str(), 1) == LOADER_OK;
  });
 } catch (const std::exception &) { return false; }
}

inline bool extract(const Package &package, const json &definition, const fs::path &destination) {
 for (const auto &entry : package.entries) {
  auto path = destination;
  auto end = entry.path.end();
  for (auto part = entry.path.begin(); part != end; ++part) {
   path /= *part;
   if (!entry.directory && std::next(part) == end) break;
   if (!directory(path, true)) return false;
  }
  if (entry.directory) continue;
  if (entry.path == L"plugin.json" && definition != package.definition) {
   auto body = definition.dump();
   if (!write_file(path, body.data(), body.size())) return false;
  } else if (!write_file(path, package.bytes.data() + entry.offset, entry.size)) return false;
 }
 return true;
}

inline bool apply(const fs::path &root, const fs::path &folder, startup_policy::Service &policy) {
 Intent intent;
 if (!intent.read(folder)) return false;
 auto current = state(root, intent);
 if (current == State::conflict) return false;
 auto staging = root / L"plugin-staging";
 auto staging_directory = directory(staging, true);
 if (!staging_directory) return false;
 if (current != State::complete) {
  auto definition = desired_definition(intent.package, intent.previous);
  if (!intent.package.guard.empty() && definition.value("enabled", true)) {
   loader_startup_network_state_v1 startup{LOADER_ABI_V1, sizeof startup, 0, 0, 0, 0, 0};
   auto guards = policy.list(intent.package.manifest.id.c_str());
   if (policy.state(&startup) != LOADER_OK || !startup.bootstrap_applied || guards["ok"] != true) return false;
   const auto &names = guards["result"]["guards"];
   if (std::find(names.begin(), names.end(), intent.package.guard) == names.end()) return false;
  }
  auto plugins = root / L"plugins", backup = intent.backup(root);
  auto plugins_directory = directory(plugins, true), backup_directory = directory(backup.parent_path(), true);
  if (!plugins_directory || !backup_directory) return false;
  auto tag = random_tag();
  if (tag.empty()) return false;
  TemporaryDirectory stage(staging / fs::u8path(tag));
  if (stage.path.empty() || !extract(intent.package, definition, stage.path) || state(root, intent) != current) return false;
  auto destination = plugins / fs::u8path(intent.package.manifest.id);
  if (current == State::ready && !intent.previous.is_null() && !move(destination, backup)) return false;
  if (!move(stage.path, destination)) {
   if (!intent.previous.is_null()) move(backup, destination);
   return false;
  }
  stage.path.clear();
 }
 auto completed = staging / fs::u8path(intent.tag + ".completed");
 if (!move(folder, completed)) return false;
 DeleteFileW(native_path(completed / L"package.sve").c_str());
 DeleteFileW(native_path(completed / L"install.json").c_str());
 RemoveDirectoryW(native_path(completed).c_str());
 return true;
}

inline bool apply_pending(const fs::path &root, startup_policy::Service &policy) {
 try {
  return visit_pending(root, [&](const fs::path &folder) { return apply(root, folder, policy); });
 } catch (const std::exception &) { return false; }
}
}
