#pragma once
#include "export_wave.h"
#include "vendor/json.hpp"
#include <algorithm>
#include <cmath>
#include <limits>
#include <random>

namespace render_wave {
namespace fs=std::filesystem;
using json=nlohmann::json;
constexpr size_t limit=16*1024*1024;
constexpr size_t mix_limit=256*1024*1024;
inline json failure(const char *code){return {{"ok",false},{"error",{{"code",code}}}};}
inline json success(json result){return {{"ok",true},{"result",std::move(result)}};}
inline bool safe_directory(const fs::path &directory){
 if(!directory.is_absolute()||directory.lexically_normal()!=directory)return false;
 bool permitted=false;fs::path current;
 for(const auto &part:directory){current/=part;auto name=part.wstring();std::transform(name.begin(),name.end(),name.begin(),::towlower);
  if(name.size()>14&&name.compare(name.size()-14,14,L".remote-render")==0)permitted=true;
  if(name==L"remote-render"){auto parent=current.parent_path().filename().wstring();std::transform(parent.begin(),parent.end(),parent.begin(),::towlower);if(parent==L"plugin-data")permitted=true;}
  DWORD a=GetFileAttributesW(current.c_str());if(a==INVALID_FILE_ATTRIBUTES||!(a&FILE_ATTRIBUTE_DIRECTORY)||(a&FILE_ATTRIBUTE_REPARSE_POINT))return false;
 }
 return permitted;
}
inline bool valid_path(const fs::path &path){auto ext=path.extension().wstring();std::transform(ext.begin(),ext.end(),ext.begin(),::towlower);return path.is_absolute()&&path.lexically_normal()==path&&ext==L".wav"&&safe_directory(path.parent_path());}
inline bool usable(const export_wave::Audio &a){return a.rate>=8000&&a.rate<=192000&&((a.format==1&&(a.bits==16||a.bits==24||a.bits==32))||(a.format==3&&a.bits==32));}
inline bool load(const fs::path &path,std::string &bytes,export_wave::Audio &audio){
 if(!valid_path(path))return false;HANDLE h=CreateFileW(path.c_str(),GENERIC_READ,FILE_SHARE_READ,nullptr,OPEN_EXISTING,FILE_FLAG_OPEN_REPARSE_POINT,nullptr);if(h==INVALID_HANDLE_VALUE)return false;
 bool ok=export_wave::inspect(h,audio)&&usable(audio)&&audio.file_bytes<=limit&&export_wave::seek(h,0);
 if(ok){bytes.resize(static_cast<size_t>(audio.file_bytes));ok=export_wave::exact(h,bytes.data(),static_cast<DWORD>(bytes.size()));}CloseHandle(h);if(!ok)bytes.clear();return ok;
}
inline json describe(const fs::path &path,const export_wave::Audio &a,bool cached){auto frames=a.audio_bytes/(a.channels*(a.bits/8));return {{"path",path.u8string()},{"sampleRate",a.rate},{"channels",a.channels},{"bitDepth",a.bits},{"frames",frames},{"duration",double(frames)/a.rate},{"cached",cached}};}
inline bool read_upload(HANDLE file,std::string &bytes){export_wave::Audio a{};if(!export_wave::inspect(file,a)||!usable(a)||a.file_bytes>limit||!export_wave::seek(file,0))return false;bytes.resize(static_cast<size_t>(a.file_bytes));if(!export_wave::exact(file,bytes.data(),static_cast<DWORD>(bytes.size()))){bytes.clear();return false;}return true;}
inline bool read_upload(const fs::path &path,std::string &bytes){export_wave::Audio a{};return load(path,bytes,a);}
inline json cached(const fs::path &path){std::string bytes;export_wave::Audio a{};if(!load(path,bytes,a))return failure("INVALID_AUDIO");return success(describe(path,a,true));}
inline json publish(const fs::path &path,const std::string &bytes){
 if(!valid_path(path)||bytes.empty()||bytes.size()>mix_limit)return failure("INVALID_AUDIO");
 std::random_device random;fs::path temporary;HANDLE h=INVALID_HANDLE_VALUE;
 for(int i=0;i<8&&h==INVALID_HANDLE_VALUE;i++){temporary=path.parent_path()/(L".render-"+std::to_wstring(random())+L".tmp");h=CreateFileW(temporary.c_str(),GENERIC_READ|GENERIC_WRITE|DELETE,0,nullptr,CREATE_NEW,FILE_ATTRIBUTE_TEMPORARY,nullptr);}
 if(h==INVALID_HANDLE_VALUE)return failure("OUTPUT_PUBLISH_FAILED");
 DWORD written=0;export_wave::Audio a{};bool valid=WriteFile(h,bytes.data(),static_cast<DWORD>(bytes.size()),&written,nullptr)&&written==bytes.size()&&export_wave::inspect(h,a)&&usable(a);
 if(!valid){FILE_DISPOSITION_INFO disposition{TRUE};SetFileInformationByHandle(h,FileDispositionInfo,&disposition,sizeof disposition);CloseHandle(h);return failure("INVALID_AUDIO");}
 auto target=path.wstring();std::vector<uint8_t> storage(sizeof(FILE_RENAME_INFO)+target.size()*sizeof(wchar_t));auto rename=reinterpret_cast<FILE_RENAME_INFO*>(storage.data());rename->ReplaceIfExists=FALSE;rename->RootDirectory=nullptr;rename->FileNameLength=static_cast<DWORD>(target.size()*sizeof(wchar_t));memcpy(rename->FileName,target.data(),rename->FileNameLength);
 if(!SetFileInformationByHandle(h,FileRenameInfo,rename,static_cast<DWORD>(storage.size()))){DWORD error=GetLastError();FILE_DISPOSITION_INFO disposition{TRUE};SetFileInformationByHandle(h,FileDispositionInfo,&disposition,sizeof disposition);CloseHandle(h);return failure(error==ERROR_ALREADY_EXISTS||error==ERROR_FILE_EXISTS?"OUTPUT_EXISTS":"OUTPUT_PUBLISH_FAILED");}CloseHandle(h);export_wave::Audio published=a;
 return success(describe(path,published,false));
}
inline float sample(const std::string &bytes,const export_wave::Audio &a,uint64_t index){
 auto p=reinterpret_cast<const uint8_t*>(bytes.data()+a.data_offset+index*(a.bits/8));
 if(a.format==3){float f;memcpy(&f,p,4);return std::isfinite(f)?f:0;}
 if(a.bits==16)return static_cast<int16_t>(export_wave::u16(p))/32768.f;
 if(a.bits==24){int32_t v=static_cast<int32_t>(uint32_t(p[0])<<8|uint32_t(p[1])<<16|uint32_t(p[2])<<24);return (v>>8)/8388608.f;}
 return static_cast<int32_t>(export_wave::u32(p))/2147483648.f;
}
inline void put16(std::string &v,size_t offset,uint16_t n){v[offset]=char(n);v[offset+1]=char(n>>8);}
inline void put32(std::string &v,size_t offset,uint32_t n){for(int i=0;i<4;i++)v[offset+i]=char(n>>(8*i));}
inline json compose(const json &args){
 try{
 if(!args.is_object()||!args.contains("output")||!args["output"].is_string()||!args.contains("clips")||!args["clips"].is_array()||args["clips"].size()>4096||!args.contains("sampleRate")||!args["sampleRate"].is_number_integer())return failure("INVALID_ARGUMENT");
 int rate=args["sampleRate"].get<int>();if(rate<8000||rate>192000)return failure("INVALID_ARGUMENT");auto output=fs::u8path(args["output"].get<std::string>());if(!valid_path(output))return failure("INVALID_ARGUMENT");
 if(GetFileAttributesW(output.c_str())!=INVALID_FILE_ATTRIBUTES)return failure("OUTPUT_EXISTS");
 struct Clip{std::string bytes;export_wave::Audio audio;int64_t first;};std::vector<Clip> clips;size_t total=0;unsigned channels=1;int64_t end=0;
 for(const auto &entry:args["clips"]){if(!entry.is_object()||!entry.contains("path")||!entry["path"].is_string()||!entry.contains("at")||!entry["at"].is_number())return failure("INVALID_ARGUMENT");
  auto path=fs::u8path(entry["path"].get<std::string>());if(path.parent_path()!=output.parent_path())return failure("INVALID_ARGUMENT");double at=entry["at"].get<double>();if(!std::isfinite(at)||std::abs(at)>3600)return failure("INVALID_ARGUMENT");
  Clip clip{};if(!load(path,clip.bytes,clip.audio))return failure("INVALID_CLIP");if(clip.audio.rate!=static_cast<uint32_t>(rate))return failure("CLIP_SAMPLE_RATE_MISMATCH");
  total+=clip.bytes.size();if(total>mix_limit)return failure("OUTPUT_TOO_LONG");clip.first=std::llround(at*rate);auto count=clip.audio.audio_bytes/(clip.audio.channels*(clip.audio.bits/8));end=(std::max)(end,clip.first+static_cast<int64_t>(count));channels=(std::max)(channels,unsigned(clip.audio.channels));clips.push_back(std::move(clip));
 }
 uint64_t frames=static_cast<uint64_t>((std::max)(end,int64_t(1)));if(frames>uint64_t(rate)*3600||frames*channels*4>mix_limit-44)return failure("OUTPUT_TOO_LONG");
 std::vector<float> mix(frames*channels,0.f);for(const auto &clip:clips){auto count=clip.audio.audio_bytes/(clip.audio.channels*(clip.audio.bits/8));for(uint64_t f=0;f<count;f++){int64_t target=clip.first+static_cast<int64_t>(f);if(target<0)continue;if(uint64_t(target)>=frames)break;for(unsigned c=0;c<channels;c++)mix[uint64_t(target)*channels+c]+=sample(clip.bytes,clip.audio,f*clip.audio.channels+(clip.audio.channels==1?0:c));}}
 uint32_t size=static_cast<uint32_t>(mix.size()*4);std::string file(44+size,'\0');memcpy(&file[0],"RIFF",4);put32(file,4,36+size);memcpy(&file[8],"WAVEfmt ",8);put32(file,16,16);put16(file,20,3);put16(file,22,channels);put32(file,24,rate);put32(file,28,rate*channels*4);put16(file,32,channels*4);put16(file,34,32);memcpy(&file[36],"data",4);put32(file,40,size);memcpy(&file[44],mix.data(),size);
 auto result=publish(output,file);if(result.value("ok",false)){result["result"]["frames"]=frames;result["result"]["duration"]=double(frames)/rate;}return result;
 }catch(const std::exception&){return failure("INVALID_ARGUMENT");}
}
}
