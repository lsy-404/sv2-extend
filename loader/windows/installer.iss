#ifndef BuildDirectory
  #error BuildDirectory must point to the Windows build output
#endif
#ifndef AppVersion
  #error AppVersion must specify the release version
#endif

[Setup]
AppId={{EAC3ED49-22EB-4F85-AD38-A1966C7748B6}
AppName=Extend Loader
AppVersion={#AppVersion}
DefaultDirName={localappdata}\SV2Extend
DisableDirPage=yes
CreateAppDir=no
Uninstallable=no
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
Compression=lzma2
SolidCompression=yes
OutputBaseFilename=SV2Extend-Setup

[Types]
Name: "full"; Description: "Extend Loader with MCP"
Name: "core"; Description: "Extend Loader only"
Name: "custom"; Description: "Custom installation"; Flags: iscustom

[Components]
Name: "core"; Description: "Extend Loader (required)"; Types: full core custom; Flags: fixed
Name: "mcp"; Description: "SV2 MCP"; Types: full
Name: "network"; Description: "Host network control (requires administrator approval)"; Types: full

[Files]
Source: "{#BuildDirectory}\ExtendLauncher.exe"; DestDir: "{tmp}\build"
Source: "{#BuildDirectory}\ExtendCore.dll"; DestDir: "{tmp}\build"
Source: "{#BuildDirectory}\Sv2Mcp.exe"; DestDir: "{tmp}\build"
Source: "{#BuildDirectory}\THIRD-PARTY-NOTICES.txt"; DestDir: "{tmp}\build"
Source: "{#BuildDirectory}\EditorLua\*"; DestDir: "{tmp}\build\EditorLua"; Flags: recursesubdirs createallsubdirs
Source: "{#BuildDirectory}\plugins\sv2.mcp\*"; DestDir: "{tmp}\build\plugins\sv2.mcp"; Components: mcp; Flags: recursesubdirs createallsubdirs
Source: "install.ps1"; DestDir: "{tmp}"
Source: "{#BuildDirectory}\network-helper.exe"; DestDir: "{tmp}\build"; Components: network
Source: "install-network-helper.ps1"; DestDir: "{tmp}"; Components: network
Source: "update-network-helper.ps1"; DestDir: "{tmp}"; Components: network

[Code]
var
  HostPage: TInputFileWizardPage;
  PluginPage: TInputFileWizardPage;

procedure InitializeWizard;
begin
  HostPage := CreateInputFilePage(wpWelcome, 'Select Synthesizer V Studio 2 Pro',
    'Select the official application', 'Choose the official synthv-studio.exe file.');
  HostPage.Add('Application:', 'Executable files (*.exe)|*.exe', '.exe');
  HostPage.Values[0] := ExpandConstant('{param:HOST|{autopf}\Synthesizer V Studio 2 Pro\synthv-studio.exe}');
  PluginPage := CreateInputFilePage(wpSelectComponents, 'Install an optional plugin',
    'Choose a plugin manifest', 'Extract the plugin ZIP first, then select its plugin.json. Leave this blank to continue without a separate package.');
  PluginPage.Add('Plugin:', 'Plugin manifest (plugin.json)|plugin.json', '.json');
  PluginPage.Values[0] := ExpandConstant('{param:PLUGIN|}');
end;

function ValidHost: Boolean;
begin
  Result := FileExists(HostPage.Values[0]) and
    (CompareText(ExtractFileName(HostPage.Values[0]), 'synthv-studio.exe') = 0);
end;

function ValidPlugin: Boolean;
begin
  Result := (PluginPage.Values[0] = '') or
    (FileExists(PluginPage.Values[0]) and
     (CompareText(ExtractFileName(PluginPage.Values[0]), 'plugin.json') = 0));
end;

function NextButtonClick(CurPageID: Integer): Boolean;
begin
  Result := True;
  if (CurPageID = HostPage.ID) and not ValidHost then begin
    MsgBox('Select the official synthv-studio.exe file.', mbError, MB_OK);
    Result := False;
  end;
  if (CurPageID = PluginPage.ID) and not ValidPlugin then begin
    MsgBox('Select plugin.json from an extracted plugin package.', mbError, MB_OK);
    Result := False;
  end;
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  ResultCode: Integer;
  Parameters: String;
begin
  if CurStep <> ssPostInstall then exit;
  if not ValidHost then
    RaiseException('Select the official synthv-studio.exe file.');
  if not ValidPlugin then
    RaiseException('Select plugin.json from an extracted plugin package.');
  Parameters := '-NoProfile -ExecutionPolicy Bypass -File ' +
    AddQuotes(ExpandConstant('{tmp}\install.ps1')) + ' -BuildDirectory ' +
    AddQuotes(ExpandConstant('{tmp}\build')) + ' -HostExecutable ' +
    AddQuotes(HostPage.Values[0]);
  if WizardIsComponentSelected('network') then
    Parameters := Parameters + ' -EnableNetworkControl';
  if not WizardIsComponentSelected('mcp') then
    Parameters := Parameters + ' -SkipBundledMcp';
  if PluginPage.Values[0] <> '' then
    Parameters := Parameters + ' -PluginPackage ' + AddQuotes(ExtractFileDir(PluginPage.Values[0]));
  if not Exec(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
      Parameters, '', SW_SHOWNORMAL, ewWaitUntilTerminated, ResultCode) then
    RaiseException('Could not start the installation script.');
  if ResultCode <> 0 then
    RaiseException('Installation failed. Review the installation script output.');
end;
