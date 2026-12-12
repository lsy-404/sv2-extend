#pragma once
#include <windows.h>
#include <algorithm>
#include <array>
#include <cstdint>
#include <filesystem>
#include <iterator>
#include <map>
#include <string_view>
#include <vector>

namespace sve_archive {
namespace fs = std::filesystem;
constexpr size_t archive_limit = 64 * 1024 * 1024;
constexpr size_t file_limit = 64 * 1024 * 1024;
constexpr uint16_t entry_limit = 256;

inline uint16_t u16(const unsigned char *p) {
 return uint16_t(p[0]) | uint16_t(p[1]) << 8;
}

inline uint32_t u32(const unsigned char *p) {
 return uint32_t(u16(p)) | uint32_t(u16(p + 2)) << 16;
}

inline uint32_t crc32(const unsigned char *data, size_t size) {
 static const auto table = [] {
  std::array<uint32_t, 256> result{};
  for (uint32_t index = 0; index < result.size(); ++index) {
   uint32_t value = index;
   for (int bit = 0; bit < 8; ++bit) value = (value >> 1) ^ ((value & 1) ? 0xedb88320u : 0);
   result[index] = value;
  }
  return result;
 }();
 uint32_t crc = 0xffffffffu;
 for (size_t index = 0; index < size; ++index) crc = table[(crc ^ data[index]) & 255] ^ (crc >> 8);
 return ~crc;
}

inline bool equal(std::wstring_view a, std::wstring_view b) {
 return CompareStringOrdinal(a.data(), int(a.size()), b.data(), int(b.size()), TRUE) == CSTR_EQUAL;
}

struct PathLess {
 bool operator()(const std::wstring &a, const std::wstring &b) const {
  return CompareStringOrdinal(a.c_str(), -1, b.c_str(), -1, TRUE) == CSTR_LESS_THAN;
 }
};

inline bool component(std::wstring_view name) {
 if (name.empty() || name.size() > 255 || name.back() == L'.' || name.back() == L' ') return false;
 if (name.find_first_of(L"\\<>:\"|?*") != name.npos) return false;
 for (wchar_t character : name) if (character < 32 || character == 127) return false;
 auto stem = name.substr(0, name.find(L'.'));
 while (!stem.empty() && stem.back() == L' ') stem.remove_suffix(1);
 for (auto reserved : {L"CON", L"PRN", L"AUX", L"NUL", L"CONIN$", L"CONOUT$"})
  if (equal(stem, reserved)) return false;
 return stem.size() != 4 || (!equal(stem.substr(0, 3), L"COM") && !equal(stem.substr(0, 3), L"LPT")) ||
        std::wstring_view(L"0123456789\u00b9\u00b2\u00b3").find(stem.back()) == stem.npos;
}

inline fs::path relative_path(std::string_view name) {
 if (name.empty() || name.size() > 512) return {};
 auto length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, name.data(), int(name.size()), nullptr, 0);
 if (!length) return {};
 std::wstring wide(size_t(length), L'\0');
 if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, name.data(), int(name.size()), wide.data(), length)) return {};
 size_t begin = 0;
 fs::path path;
 for (;;) {
  auto end = wide.find(L'/', begin);
  auto part = std::wstring_view(wide).substr(begin, end == wide.npos ? end : end - begin);
  if (!component(part)) return {};
  path /= part;
  if (end == wide.npos) return path;
  begin = end + 1;
 }
}

struct Entry {
 fs::path path;
 size_t offset, size;
 bool directory;
};

inline bool read(const std::vector<unsigned char> &data, std::vector<Entry> &entries) {
 constexpr size_t end_size = 22, central_size = 46, local_size = 30;
 if (data.size() < end_size || data.size() > archive_limit) return false;
 size_t end = data.size() - end_size;
 const auto *bytes = data.data();
 const auto *tail = bytes + end;
 if (u32(tail) != 0x06054b50 || u16(tail + 4) || u16(tail + 6) || u16(tail + 20)) return false;
 auto count = u16(tail + 10);
 size_t central = u32(tail + 16);
 if (!count || count > entry_limit || count != u16(tail + 8) || central > end || u32(tail + 12) != end - central) return false;

 struct Name { std::wstring spelling; bool directory, explicit_entry; };
 std::map<std::wstring, Name, PathLess> names;
 std::vector<std::pair<size_t, size_t>> ranges;
 size_t cursor = central;
 for (uint16_t index = 0; index < count; ++index) {
  if (end - cursor < central_size) return false;
  const auto *record = bytes + cursor;
  auto flags = u16(record + 8), length = u16(record + 28), extra = u16(record + 30), comment = u16(record + 32);
  size_t size = u32(record + 24), local = u32(record + 42);
  if (u32(record) != 0x02014b50 || (flags & ~0x0800) || u16(record + 10) || u16(record + 34) || !length ||
      size > file_limit || size != u32(record + 20) || size_t(length) + extra + comment > end - cursor - central_size ||
      local > central || central - local < local_size) return false;
  std::string_view name(reinterpret_cast<const char *>(record + central_size), length);
  auto crc = u32(record + 16), attributes = u32(record + 38);
  bool directory = name.back() == '/';
  auto unix_type = (attributes >> 16) & 0170000;
  if ((unix_type && unix_type != (directory ? 0040000u : 0100000u)) ||
      (attributes & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DEVICE)) ||
      ((attributes & FILE_ATTRIBUTE_DIRECTORY) && !directory) || (directory && size)) return false;

  const auto *header = bytes + local;
  auto local_extra = u16(header + 28);
  size_t payload = local + local_size + length + local_extra;
  if (u32(header) != 0x04034b50 || u16(header + 6) != flags || u16(header + 8) || u32(header + 14) != crc ||
      u32(header + 18) != size || u32(header + 22) != size || u16(header + 26) != length || payload > central ||
      size > central - payload || std::string_view(reinterpret_cast<const char *>(header + local_size), length) != name) return false;
  auto path = relative_path(name.substr(0, name.size() - (directory ? 1 : 0)));
  if (path.empty() || crc32(bytes + payload, size) != crc) return false;

  fs::path prefix;
  for (auto part = path.begin(); part != path.end(); ++part) {
   prefix /= *part;
   auto spelling = prefix.wstring();
   bool final = std::next(part) == path.end(), folder = !final || directory;
   auto [found, inserted] = names.emplace(spelling, Name{spelling, folder, final});
   if (!inserted) {
    auto &prior = found->second;
    if (prior.spelling != spelling || prior.directory != folder || (final && prior.explicit_entry)) return false;
    prior.explicit_entry |= final;
   }
  }
  ranges.emplace_back(local, payload + size);
  entries.push_back({std::move(path), payload, size, directory});
  cursor += central_size + length + extra + comment;
 }
 if (cursor != end) return false;
 std::sort(ranges.begin(), ranges.end());
 cursor = 0;
 for (auto range : ranges) {
  if (range.first != cursor) return false;
  cursor = range.second;
 }
 return cursor == central;
}
}
