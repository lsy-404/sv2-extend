#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <shellapi.h>
#include <shlobj.h>
#include <commdlg.h>
#include <sddl.h>
#include <stddef.h>
#include <stdint.h>
#include <filesystem>
#include <iostream>
#include <string>
#include <vector>
#include "bootstrap.h"
#include "early_entry_blob.h"
#include "managed_host.h"
#include "transient_layout.h"
#include "startup_policy.h"
#include "plugin_install.h"
#include "portable_network.h"
#include "network_control.h"
namespace fs=std::filesystem;
struct Handle{HANDLE h=nullptr;~Handle(){if(h&&h!=INVALID_HANDLE_VALUE)CloseHandle(h);}};
static bool contains_path(const fs::path &parent,const fs::path &child){auto p=parent.begin(),c=child.begin();for(;p!=parent.end();++p,++c){if(c==child.end()||CompareStringOrdinal(p->c_str(),-1,c->c_str(),-1,TRUE)!=CSTR_EQUAL)return false;}return true;}
static std::wstring quoted(const std::wstring &s){std::wstring result=L"\"";unsigned slashes=0;for(wchar_t c:s){if(c==L'\\'){slashes++;continue;}if(c==L'\"')result.append(slashes*2+1,L'\\');else result.append(slashes,L'\\');slashes=0;result+=c;}result.append(slashes*2,L'\\');return result+L'\"';}
static bool full_trust(){Handle token;if(!OpenProcessToken(GetCurrentProcess(),TOKEN_QUERY,&token.h))return false;DWORD app=0,size=0;return GetTokenInformation(token.h,TokenIsAppContainer,&app,sizeof app,&size)&&size==sizeof app&&!app;}
static bool pe64(const fs::path &path){Handle file{CreateFileW(path.c_str(),GENERIC_READ,FILE_SHARE_READ,nullptr,OPEN_EXISTING,FILE_ATTRIBUTE_NORMAL,nullptr)};if(file.h==INVALID_HANDLE_VALUE)return false;Handle map{CreateFileMappingW(file.h,nullptr,PAGE_READONLY,0,0,nullptr)};if(!map.h)return false;auto base=(const BYTE*)MapViewOfFile(map.h,FILE_MAP_READ,0,0,0);if(!base)return false;LARGE_INTEGER size{};GetFileSizeEx(file.h,&size);bool valid=false;if(size.QuadPart>0&&uint64_t(size.QuadPart)>sizeof(IMAGE_DOS_HEADER)){auto dos=(const IMAGE_DOS_HEADER*)base;if(dos->e_magic==IMAGE_DOS_SIGNATURE&&dos->e_lfanew>0&&uint64_t(dos->e_lfanew)+sizeof(IMAGE_NT_HEADERS64)<=uint64_t(size.QuadPart)){auto nt=(const IMAGE_NT_HEADERS64*)(base+dos->e_lfanew);valid=nt->Signature==IMAGE_NT_SIGNATURE&&nt->FileHeader.Machine==IMAGE_FILE_MACHINE_AMD64&&nt->OptionalHeader.Magic==IMAGE_NT_OPTIONAL_HDR64_MAGIC;}}UnmapViewOfFile(base);return valid;}
static int launch(int argc,wchar_t **argv,bool portable=false){
 bool fixture=argc>=4&&std::wstring(argv[1])==L"--fixture";
 bool prepare=(argc==4||argc==6)&&std::wstring(argv[1])==L"--prepare-host";
 bool official=prepare||(argc>=4&&(std::wstring(argv[1])==L"--host"||std::wstring(argv[1])==L"--host-clean"));
 bool clean=argc>=4&&(std::wstring(argv[1])==L"--host-clean"||std::wstring(argv[1])==L"--managed-clean-fixture");
 bool managed=official||clean||(argc>=4&&std::wstring(argv[1])==L"--managed-fixture");
 if(managed&&!full_trust())return 77;
 if(!fixture&&!managed){std::wcerr<<L"ExtendLauncher --host|--host-clean <official-synthv-studio.exe> <profile-directory>\nExtendLauncher --fixture <test-host.exe> <profile-directory> [host arguments]\n";return 64;}
 try{
 fs::path host=fs::canonical(argv[2]),profile=fs::weakly_canonical(fs::absolute(argv[3]));if(managed&&(contains_path(host.parent_path(),profile)||contains_path(profile,host.parent_path())))return 78;fs::create_directories(profile);profile=fs::canonical(profile);
 wchar_t module[MAX_PATH*4];DWORD length=GetModuleFileNameW(nullptr,module,DWORD(std::size(module)));if(!length||length>=std::size(module))return 65;
 fs::path core=fs::canonical(fs::path(module).parent_path()/L"ExtendCore.dll");
 auto filename=host.filename().wstring();for(auto &c:filename)c=towlower(c);if(fixture&&(filename.find(L"synthv")!=std::wstring::npos||filename.find(L"synthesizer")!=std::wstring::npos))return 78;
 if(official&&filename!=L"synthv-studio.exe")return 78;
 managed_host::State host_state;bool portable_network_ready=false;
 if(managed){auto relative=profile.lexically_relative(host.parent_path());if(!relative.empty()&&*relative.begin()!=L"..")return 78;host_state.prepare(host,profile,core,official,clean);if(official&&!clean&&!prepare)transient_layout::retire(host_state.data/L"Roaming"/L"Dreamtonics"/L"Synthesizer V Studio 2"/L"settings"/L"settings.xml",profile);host=host_state.host;}
 if(!pe64(host)||!pe64(core)||core.wstring().size()>16000)return 65;
 windows_network::State startup_network_state;
 if(managed){
  if(!plugin_storage::install(profile))return 79;startup_policy::Service policy(GetCurrentThreadId());loader_startup_network_state_v1 state{LOADER_ABI_V1,sizeof state,0,0,0,0,0};
  if(!prepare&&!plugin_install::prepare_startup(profile,policy))return 79;
  if(policy.state(&state)!=LOADER_OK)return 79;
  if(portable)portable_network_ready=portable_network::prepare(profile,state.requested_blocked!=0);
  if(portable&&!portable_network_ready&&state.requested_blocked)return 80;
  if(prepare){
   if(argc==4)return 0;
   auto owner=fs::path(argv[4]).u8string(),guard=fs::path(argv[5]).u8string();
   return policy.set(owner.c_str(),guard.c_str(),1)==LOADER_OK?0:79;
  }
  windows_network::Controller network(host.wstring());
  bool needs_change=state.requested_blocked!=0;
  if(!needs_change&&!network.adopt(false))needs_change=network.adopt(true);
  if(needs_change){
   if(!network.request(state.requested_blocked!=0))return portable&&state.requested_blocked?80:79;
   const ULONGLONG end=GetTickCount64()+40000;windows_network::State value;
   do{value=network.state();if(!value.pending)break;Sleep(20);}while(GetTickCount64()<end);
   if(value.pending||value.error||!value.policy_applied||value.applied_blocked!=(state.requested_blocked!=0))return portable&&state.requested_blocked?80:79;
  }
  startup_network_state=network.state();
 }
 HMODULE image=LoadLibraryExW(core.c_str(),nullptr,DONT_RESOLVE_DLL_REFERENCES);if(!image)return 66;
 auto entry=GetProcAddress(image,"ExtendInitialize");uintptr_t rva=(uintptr_t)entry-(uintptr_t)image;FreeLibrary(image);if(!entry||rva>UINT32_MAX)return 66;
 // Environment inherited only by this child; launcher exits after initialization.
 SetEnvironmentVariableW(L"OPEN_SV2_CLEAN_PROFILE_SUPPORTED",L"1");
 SetEnvironmentVariableW(L"OPEN_SV2_LOADER_DATA_DIR",profile.c_str());SetEnvironmentVariableW(L"OPEN_SV2_WINDOWS_FIXTURE",fixture?L"1":nullptr);SetEnvironmentVariableW(L"OPEN_SV2_WINDOWS_MANAGED",managed?L"1":nullptr);
 SetEnvironmentVariableW(L"OPEN_SV2_NETWORK_BOOTSTRAP_HANDLE",managed?std::to_wstring((uintptr_t)host_state.network_handoff.read_handle()).c_str():nullptr);
 if(managed){SetEnvironmentVariableW(L"OPEN_SV2_HOST_DATA_DIR",host_state.data.c_str());SetEnvironmentVariableW(L"APPDATA",(host_state.data/L"Roaming").c_str());SetEnvironmentVariableW(L"LOCALAPPDATA",(host_state.data/L"Local").c_str());SetEnvironmentVariableW(L"TEMP",(host_state.data/L"Temp").c_str());SetEnvironmentVariableW(L"TMP",(host_state.data/L"Temp").c_str());SetEnvironmentVariableW(L"OPEN_SV2_HOST_JOB_HANDLE",std::to_wstring((uintptr_t)host_state.job_query).c_str());}
 std::wstring command=quoted(host.wstring());for(int i=4;i<argc;i++)command+=L" "+quoted(argv[i]);
 STARTUPINFOEXW startup{};startup.StartupInfo.cb=managed?sizeof startup:sizeof startup.StartupInfo;startup.lpAttributeList=managed?host_state.attributes:nullptr;PROCESS_INFORMATION process{};
 if(!CreateProcessW(host.c_str(),command.data(),nullptr,nullptr,managed?TRUE:FALSE,CREATE_SUSPENDED|(managed?EXTENDED_STARTUPINFO_PRESENT:0),nullptr,host.parent_path().c_str(),&startup.StartupInfo,&process))return 67;
 Handle child{process.hProcess},thread{process.hThread};bool resumed=false;
 auto fail=[&](int code){TerminateProcess(child.h,DWORD(code));WaitForSingleObject(child.h,5000);return code;};
 if(managed&&!AssignProcessToJobObject(host_state.job,child.h))return fail(76);
 if(managed){std::wstring physical;if(startup_network_state.policy_applied&&(!windows_network::canonical_executable_path(host.wstring(),physical)||!host_state.network_handoff.publish(child.h,physical,startup_network_state.generation,startup_network_state.requested_blocked,startup_network_state.applied_blocked,true)))return fail(79);if(!host_state.network_handoff.seal())return fail(79);}
 const auto path=core.wstring();const SIZE_T total=sizeof(extend_remote_context)+(path.size()+1)*sizeof(wchar_t);
 auto remote=(BYTE*)VirtualAllocEx(child.h,nullptr,total,MEM_COMMIT|MEM_RESERVE,PAGE_READWRITE);
 auto code=VirtualAllocEx(child.h,nullptr,sizeof extend_apc_blob,MEM_COMMIT|MEM_RESERVE,PAGE_READWRITE);if(!remote||!code)return fail(68);
 extend_remote_context context{};context.initialize_rva=DWORD(rva);context.path_length=WORD(path.size()*2);context.path_capacity=context.path_length+2;context.path_pointer=(uintptr_t)(remote+sizeof context);
 SIZE_T written=0;DWORD old=0;
 if(!WriteProcessMemory(child.h,remote,&context,sizeof context,&written)||written!=sizeof context||!WriteProcessMemory(child.h,remote+sizeof context,path.c_str(),(path.size()+1)*2,&written)||written!=(path.size()+1)*2||!WriteProcessMemory(child.h,code,extend_apc_blob,sizeof extend_apc_blob,&written)||written!=sizeof extend_apc_blob||!VirtualProtectEx(child.h,code,sizeof extend_apc_blob,PAGE_EXECUTE_READ,&old)||!FlushInstructionCache(child.h,code,sizeof extend_apc_blob))return fail(68);
 if(!QueueUserAPC((PAPCFUNC)code,thread.h,(ULONG_PTR)remote)||ResumeThread(thread.h)==DWORD(-1))return fail(69);resumed=true;(void)resumed;
 const ULONGLONG deadline=GetTickCount64()+15000;
 while(GetTickCount64()<deadline){
  if(WaitForSingleObject(child.h,0)==WAIT_OBJECT_0)return 70;
  SIZE_T read=0;if(!ReadProcessMemory(child.h,remote,&context,sizeof context,&read)||read!=sizeof context)return fail(71);
  if(context.complete){if(context.result||!context.module){std::cerr<<"Core initialization failed: "<<context.result<<'\n';return fail(72);}std::cout<<"{\"hostPid\":"<<process.dwProcessId<<",\"launcherPid\":"<<GetCurrentProcessId()<<",\"residentCore\":true,\"fixtureOnly\":"<<(fixture?"true":"false")<<",\"appContainer\":"<<"false"<<",\"dataCopied\":"<<(host_state.copied?"true":"false")<<"}\n";return 0;}
  Sleep(10);
 }
 // The remote APC storage stays allocated until process exit: completion is
 // published before the final ret, so freeing it here would race execution.
 return fail(74);
 }catch(const std::exception &e){std::cerr<<e.what()<<'\n';return 75;}
}
static bool portable_root(const fs::path &root){
 DWORD attributes=GetFileAttributesW(root.c_str());
 if(attributes!=INVALID_FILE_ATTRIBUTES)return (attributes&FILE_ATTRIBUTE_DIRECTORY)&&!(attributes&FILE_ATTRIBUTE_REPARSE_POINT);
 if(GetLastError()!=ERROR_FILE_NOT_FOUND&&GetLastError()!=ERROR_PATH_NOT_FOUND)return false;
 auto sid=portable_network::current_sid();if(sid.empty())return false;
 std::wstring descriptor=L"D:P(A;OICI;FA;;;"+sid+L")(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)";
 PSECURITY_DESCRIPTOR security=nullptr;if(!ConvertStringSecurityDescriptorToSecurityDescriptorW(descriptor.c_str(),SDDL_REVISION_1,&security,nullptr))return false;
 SECURITY_ATTRIBUTES options{sizeof options,security,FALSE};BOOL created=CreateDirectoryW(root.c_str(),&options);DWORD error=created?ERROR_SUCCESS:GetLastError();LocalFree(security);
 if(!created&&error!=ERROR_ALREADY_EXISTS)return false;
 attributes=GetFileAttributesW(root.c_str());return attributes!=INVALID_FILE_ATTRIBUTES&&(attributes&FILE_ATTRIBUTE_DIRECTORY)&&!(attributes&FILE_ATTRIBUTE_REPARSE_POINT);
}
static int launch_portable(){
 wchar_t local_data[MAX_PATH];if(FAILED(SHGetFolderPathW(nullptr,CSIDL_LOCAL_APPDATA|CSIDL_FLAG_CREATE,nullptr,SHGFP_TYPE_CURRENT,local_data)))return 65;
 fs::path root=fs::path(local_data)/L"SV2Extend";if(!portable_root(root))return 65;
 wchar_t saved[32768]{};DWORD saved_size=sizeof saved;fs::path host;
 if(RegGetValueW(HKEY_CURRENT_USER,L"Software\\SV2Extend",L"OfficialHost",RRF_RT_REG_SZ,nullptr,saved,&saved_size)==ERROR_SUCCESS)host=saved;
 std::error_code host_error;
 if(host.empty()||!fs::is_regular_file(host,host_error)){
  wchar_t program_files[MAX_PATH];if(SUCCEEDED(SHGetFolderPathW(nullptr,CSIDL_PROGRAM_FILES,nullptr,SHGFP_TYPE_CURRENT,program_files)))host=fs::path(program_files)/L"Synthesizer V Studio 2 Pro"/L"synthv-studio.exe";
 }
 if(host.empty()||!fs::is_regular_file(host,host_error)){
  HMODULE dialog=LoadLibraryExW(L"comdlg32.dll",nullptr,LOAD_LIBRARY_SEARCH_SYSTEM32);if(!dialog)return 65;
  using OpenFile=BOOL (WINAPI *)(LPOPENFILENAMEW);auto open_file=reinterpret_cast<OpenFile>(GetProcAddress(dialog,"GetOpenFileNameW"));
  wchar_t selected[32768]=L"synthv-studio.exe";OPENFILENAMEW options{};options.lStructSize=sizeof options;options.lpstrFilter=L"Synthesizer V Studio 2\0synthv-studio.exe\0\0";options.lpstrFile=selected;options.nMaxFile=DWORD(std::size(selected));options.lpstrTitle=L"选择官方 Synthesizer V Studio 2";options.Flags=OFN_FILEMUSTEXIST|OFN_PATHMUSTEXIST|OFN_NOCHANGEDIR;
  bool chosen=open_file&&open_file(&options);FreeLibrary(dialog);if(!chosen)return 0;host=selected;
 }
 auto canonical_host=fs::canonical(host,host_error);
 if(!host_error&&CompareStringOrdinal(canonical_host.filename().c_str(),-1,L"synthv-studio.exe",-1,TRUE)==CSTR_EQUAL&&pe64(canonical_host)){
  HKEY key=nullptr;if(RegCreateKeyExW(HKEY_CURRENT_USER,L"Software\\SV2Extend",0,nullptr,0,KEY_SET_VALUE,nullptr,&key,nullptr)==ERROR_SUCCESS){auto value=canonical_host.wstring();RegSetValueExW(key,L"OfficialHost",0,REG_SZ,reinterpret_cast<const BYTE*>(value.c_str()),DWORD((value.size()+1)*sizeof(wchar_t)));RegCloseKey(key);}
 }
 std::wstring host_arg=host.wstring(),profile=(root/L"Profile").wstring();
 wchar_t name[]=L"ExtendLauncher",mode[]=L"--host";wchar_t *args[]={name,mode,host_arg.data(),profile.data()};
 return launch(4,args,true);
}
int WINAPI wWinMain(HINSTANCE,HINSTANCE,PWSTR,int){
 int argc=0;wchar_t **argv=CommandLineToArgvW(GetCommandLineW(),&argc);if(!argv)return 64;
 int result=argc==1?launch_portable():launch(argc,argv);LocalFree(argv);
 if(argc==1&&result)MessageBoxW(nullptr,result==80?L"无法应用启动联网保护。请检查网络助手并重新打开 Extend Loader，按提示启用联网控制。":L"启动失败，请检查官方程序位置和配置目录权限。",L"Extend Loader",MB_OK|MB_ICONERROR);
 return result;
}
