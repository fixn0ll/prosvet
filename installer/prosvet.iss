#ifndef AppVersion
  #define AppVersion "0.1.0"
#endif

[Setup]
AppId={{8D4E2F1A-7B93-4C5E-A211-3F8C9E54B201}
AppName=Prosvet
AppVersion={#AppVersion}
AppPublisher=fixn0ll
AppPublisherURL=https://github.com/fixn0ll/prosvet
AppSupportURL=https://github.com/fixn0ll/prosvet/releases
AppUpdatesURL=https://github.com/fixn0ll/prosvet/releases
DefaultDirName={localappdata}\Programs\Prosvet
DefaultGroupName=Prosvet
PrivilegesRequired=lowest
DisableProgramGroupPage=yes
AppMutex=Local\ProsvetSingleInstanceMutex
CloseApplications=yes
RestartApplications=yes
SetupIconFile=..\assets\app.ico
UninstallDisplayIcon={app}\prosvet.exe
OutputDir=..\dist
OutputBaseFilename=ProsvetSetup
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern dynamic

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"
Name: "russian"; MessagesFile: "compiler:Languages\Russian.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"

[Files]
Source: "..\bin\prosvet.exe"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{group}\Prosvet"; Filename: "{app}\prosvet.exe"
Name: "{autodesktop}\Prosvet"; Filename: "{app}\prosvet.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\prosvet.exe"; Description: "{cm:LaunchProgram,Prosvet}"; Flags: nowait postinstall
