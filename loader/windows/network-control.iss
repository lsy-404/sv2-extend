#ifndef BuildDirectory
  #error BuildDirectory must point to the Windows build output
#endif
#ifndef AppVersion
  #error AppVersion must specify the release version
#endif

[Setup]
AppName=Extend Network Control
AppVersion={#AppVersion}
CreateAppDir=no
Uninstallable=no
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputBaseFilename=ExtendNetwork
DisableReadyPage=no
DisableFinishedPage=yes

[Files]
Source: "{#BuildDirectory}\network-helper.exe"; DestDir: "{tmp}"
Source: "install-network-helper.ps1"; DestDir: "{tmp}"

[Code]
procedure CurStepChanged(CurStep: TSetupStep);
var
  ResultCode: Integer;
  Parameters, Profile, UserSid, Helper: String;
begin
  if CurStep <> ssPostInstall then exit;
  Profile := ExpandConstant('{param:PROFILE|}');
  UserSid := ExpandConstant('{param:SID|}');
  if (Profile = '') or (Pos('"', Profile) > 0) or (Pos('"', UserSid) > 0) or
     (Pos('S-1-', UserSid) <> 1) or (Pos(' ', UserSid) > 0) or
     not FileExists(AddBackslash(Profile) + 'runtime\Synthesizer V Studio 2 Pro\synthv-studio.exe') then
    RaiseException('Start network configuration from Extend Loader.');
  Helper := ExpandConstant('{tmp}\network-helper.exe');
  Parameters := '-NoProfile -ExecutionPolicy RemoteSigned -File ' +
    AddQuotes(ExpandConstant('{tmp}\install-network-helper.ps1')) +
    ' -Helper ' + AddQuotes(Helper) + ' -ExpectedSha256 ' + GetSHA256OfFile(Helper) +
    ' -Profile ' + AddQuotes(Profile) + ' -UserSid ' + UserSid;
  if not Exec(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
      Parameters, '', SW_SHOWNORMAL, ewWaitUntilTerminated, ResultCode) then
    RaiseException('Could not start network configuration.');
  if ResultCode <> 0 then
    RaiseException('Network configuration was not completed.');
end;
