; KodeWeb Explorer Server - instalador do Windows (Inno Setup 6)
; Compile depois de "npm run build": ISCC /DAppVersion=1.0.0 windows\installer.iss

#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif
#define BuildDir "..\build\win32-x64"

[Setup]
AppId={{5B7C3E2A-9D41-4F6B-A8E3-2C1D7F0B6E95}
AppName=KodeWeb Explorer Server
AppVersion={#AppVersion}
AppPublisher=Laralabs
AppPublisherURL=https://kodeweb.app.br/explorer/server/
AppSupportURL=https://github.com/laraantunes/kodeweb-explorer-server
DefaultDirName={autopf}\KodeWeb Explorer Server
DisableDirPage=auto
DisableProgramGroupPage=yes
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
OutputDir=..\build
OutputBaseFilename=KodeWeb-Explorer-Server-Setup-{#AppVersion}
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
UninstallDisplayName=KodeWeb Explorer Server
CloseApplications=no

[Languages]
Name: "pt"; MessagesFile: "compiler:Languages\BrazilianPortuguese.isl"

[InstallDelete]
; Versão anterior do programa (os dados ficam em outra pasta e não são tocados)
Type: filesandordirs; Name: "{app}\app"
Type: filesandordirs; Name: "{app}\runtime"

[Files]
Source: "{#BuildDir}\*"; DestDir: "{app}"; Flags: recursesubdirs createallsubdirs ignoreversion

[Icons]
Name: "{autoprograms}\KodeWeb Explorer"; Filename: "http://localhost:{code:GetPort}"

[Run]
Filename: "http://localhost:{code:GetPort}"; Description: "Abrir o KodeWeb Explorer para criar o usuário"; Flags: shellexec postinstall skipifsilent nowait

[UninstallRun]
Filename: "powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\server.ps1"" uninstall"; Flags: runhidden waituntilterminated; RunOnceId: "RemoveService"

[UninstallDelete]
Type: files; Name: "{app}\service\KodeWebExplorer.xml"
Type: files; Name: "{app}\service\php.ini"
Type: filesandordirs; Name: "{app}\service"

[Code]
var
  FilesPage: TInputDirWizardPage;
  AccessPage: TInputOptionWizardPage;
  PortPage: TInputQueryWizardPage;
  UpdatePage: TInputOptionWizardPage;
  DownloadPage: TDownloadWizardPage;

function GetPort(Param: String): String;
begin
  Result := Trim(PortPage.Values[0]);
end;

procedure InitializeWizard;
begin
  FilesPage := CreateInputDirPage(wpSelectDir,
    'Pasta dos arquivos', 'Qual pasta o KodeWeb Explorer vai mostrar?',
    'Escolha a pasta ou o disco com os arquivos que você quer acessar pelo navegador. ' +
    'Os arquivos não são movidos nem alterados pela instalação.', False, '');
  FilesPage.Add('Pasta:');
  FilesPage.Values[0] := GetPreviousData('Files', '');

  AccessPage := CreateInputOptionPage(FilesPage.ID,
    'Acesso', 'De onde o KodeWeb Explorer pode ser aberto?',
    'O Tailscale e outros túneis funcionam nas duas opções.', True, False);
  AccessPage.Add('Rede local: outros aparelhos da casa acessam pelo endereço deste computador');
  AccessPage.Add('Somente este computador (indicado para quem usa só o Tailscale ou outro túnel)');
  if GetPreviousData('Access', 'lan') = 'local' then
    AccessPage.SelectedValueIndex := 1
  else
    AccessPage.SelectedValueIndex := 0;

  PortPage := CreateInputQueryPage(AccessPage.ID,
    'Porta', 'Em qual porta o KodeWeb Explorer vai responder?',
    'Mantenha 8082, a menos que outro programa já use essa porta.');
  PortPage.Add('Porta:', False);
  PortPage.Values[0] := GetPreviousData('Port', '8082');

  UpdatePage := CreateInputOptionPage(PortPage.ID,
    'Atualizações', 'O KodeWeb Explorer Server pode se atualizar sozinho?',
    'Uma vez por dia, de madrugada, e alguns minutos depois de ligar o computador, o Server procura uma versão nova ' +
    'e a instala sem abrir janelas. Se a versão nova não responder, a anterior volta. ' +
    'Também é possível atualizar a qualquer momento pelo botão Atualizar do Explorer.', False, False);
  UpdatePage.Add('Atualizar automaticamente');
  UpdatePage.Values[0] := GetPreviousData('AutoUpdate', '1') <> '0';

  DownloadPage := CreateDownloadPage(SetupMessage(msgWizardPreparing), SetupMessage(msgPreparingDesc), nil);
end;

procedure RegisterPreviousData(PreviousDataKey: Integer);
var
  Access: String;
begin
  if AccessPage.SelectedValueIndex = 1 then Access := 'local' else Access := 'lan';
  SetPreviousData(PreviousDataKey, 'Files', FilesPage.Values[0]);
  SetPreviousData(PreviousDataKey, 'Access', Access);
  SetPreviousData(PreviousDataKey, 'Port', GetPort(''));
  if UpdatePage.Values[0] then
    SetPreviousData(PreviousDataKey, 'AutoUpdate', '1')
  else
    SetPreviousData(PreviousDataKey, 'AutoUpdate', '0');
end;

function NeedsVCRedist: Boolean;
begin
  Result := not (FileExists(ExpandConstant('{sys}\vcruntime140.dll')) and
                 FileExists(ExpandConstant('{sys}\vcruntime140_1.dll')) and
                 FileExists(ExpandConstant('{sys}\msvcp140.dll')));
end;

function InstallVCRedist: Boolean;
var
  Exe: String;
  Code: Integer;
begin
  Result := False;
  DownloadPage.Clear;
  DownloadPage.Add('https://aka.ms/vs/17/release/vc_redist.x64.exe', 'vc_redist.x64.exe', '');
  DownloadPage.Show;
  try
    try
      DownloadPage.Download;
    except
      MsgBox('Não foi possível baixar o Microsoft Visual C++ Redistributable: ' + GetExceptionMessage, mbError, MB_OK);
      Exit;
    end;
  finally
    DownloadPage.Hide;
  end;
  Exe := ExpandConstant('{tmp}\vc_redist.x64.exe');
  // Só executa se a assinatura digital for válida e da Microsoft
  if not Exec('powershell.exe', '-NoProfile -Command "$s = Get-AuthenticodeSignature -LiteralPath ''' + Exe + '''; ' +
      'if ($s.Status -eq ''Valid'' -and $s.SignerCertificate.Subject -like ''*O=Microsoft Corporation*'') { exit 0 } else { exit 1 }"',
      '', SW_HIDE, ewWaitUntilTerminated, Code) or (Code <> 0) then
  begin
    MsgBox('O arquivo baixado do Visual C++ Redistributable não tem uma assinatura válida da Microsoft. A instalação foi interrompida.', mbError, MB_OK);
    Exit;
  end;
  // 1638: já existe uma versão mais nova; 3010: pede reinício, mas funciona agora
  Result := Exec(Exe, '/install /quiet /norestart', '', SW_HIDE, ewWaitUntilTerminated, Code) and
            ((Code = 0) or (Code = 1638) or (Code = 3010));
  if not Result then
    MsgBox('A instalação do Microsoft Visual C++ Redistributable falhou (código ' + IntToStr(Code) + ').', mbError, MB_OK);
end;

function NextButtonClick(CurPageID: Integer): Boolean;
var
  Port: Integer;
begin
  Result := True;
  if CurPageID = FilesPage.ID then
  begin
    if (Trim(FilesPage.Values[0]) = '') or not DirExists(FilesPage.Values[0]) then
    begin
      MsgBox('Escolha uma pasta que exista.', mbError, MB_OK);
      Result := False;
    end else if (Pos('"', FilesPage.Values[0]) > 0) or (Pos('%', FilesPage.Values[0]) > 0) then
    begin
      MsgBox('O caminho da pasta não pode ter aspas nem o caractere %.', mbError, MB_OK);
      Result := False;
    end;
  end else if CurPageID = PortPage.ID then
  begin
    Port := StrToIntDef(GetPort(''), 0);
    if (Port < 1) or (Port > 65535) then
    begin
      MsgBox('Informe uma porta entre 1 e 65535.', mbError, MB_OK);
      Result := False;
    end;
  end else if (CurPageID = wpReady) and NeedsVCRedist then
    Result := InstallVCRedist;
end;

function UpdateReadyMemo(Space, NewLine, MemoUserInfoInfo, MemoDirInfo, MemoTypeInfo,
  MemoComponentsInfo, MemoGroupInfo, MemoTasksInfo: String): String;
var
  Access, Updates: String;
begin
  if AccessPage.SelectedValueIndex = 1 then Access := 'somente este computador' else Access := 'rede local';
  if UpdatePage.Values[0] then Updates := 'automáticas' else Updates := 'somente pelo botão Atualizar do Explorer';
  Result := MemoDirInfo + NewLine + NewLine +
    'Pasta dos arquivos:' + NewLine + Space + FilesPage.Values[0] + NewLine + NewLine +
    'Acesso:' + NewLine + Space + Access + ', porta ' + GetPort('') + NewLine + NewLine +
    'Atualizações:' + NewLine + Space + Updates + NewLine + NewLine +
    'Dados do Explorer (usuário, configurações, Lixeira):' + NewLine + Space + ExpandConstant('{commonappdata}\KodeWeb Explorer');
  if NeedsVCRedist then
    Result := Result + NewLine + NewLine + 'Também será instalado:' + NewLine + Space + 'Microsoft Visual C++ Redistributable (x64)';
end;

// A versão anterior precisa parar antes de os arquivos serem trocados
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Code: Integer;
begin
  Result := '';
  // Sem janelas (atualização pelo update.ps1): vale o que foi respondido na instalação anterior.
  // Faltando algo, nada é apagado e o instalador termina com erro.
  if WizardSilent then
  begin
    if (Trim(FilesPage.Values[0]) = '') or not DirExists(FilesPage.Values[0]) then
    begin
      Result := 'A pasta dos arquivos da instalação anterior não foi encontrada: ' + FilesPage.Values[0];
      Exit;
    end;
    if NeedsVCRedist then
    begin
      Result := 'Falta o Microsoft Visual C++ Redistributable (x64).';
      Exit;
    end;
  end;
  Exec('powershell.exe', '-NoProfile -Command "Stop-Service KodeWebExplorer -ErrorAction SilentlyContinue"',
    '', SW_HIDE, ewWaitUntilTerminated, Code);
end;

// "D:\" virou "D:\." porque a barra antes das aspas seria lida como escape
function QuotePathArg(Path: String): String;
begin
  if Copy(Path, Length(Path), 1) = '\' then Path := Path + '.';
  Result := '"' + Path + '"';
end;

function ReadLog(FileName: String): String;
var
  Lines: TArrayOfString;
  I: Integer;
begin
  Result := '';
  if LoadStringsFromFile(FileName, Lines) then
    for I := 0 to GetArrayLength(Lines) - 1 do
      if (Pos('ERRO:', Lines[I]) = 1) or (Pos('AVISO:', Lines[I]) = 1) or (Pos('WARNING:', Lines[I]) = 1) then
        Result := Result + Lines[I] + #13#10;
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  Params, LogFile, Messages: String;
  Code: Integer;
begin
  if CurStep <> ssPostInstall then Exit;
  WizardForm.StatusLabel.Caption := 'Instalando e iniciando o serviço...';
  LogFile := ExpandConstant('{tmp}\server-install.log');
  Params := '-NoProfile -ExecutionPolicy Bypass -File ' + QuotePathArg(ExpandConstant('{app}\server.ps1')) +
    ' install -Files ' + QuotePathArg(FilesPage.Values[0]) + ' -Port ' + GetPort('') +
    ' -LogFile ' + QuotePathArg(LogFile);
  if AccessPage.SelectedValueIndex = 1 then Params := Params + ' -LocalOnly';
  if not UpdatePage.Values[0] then Params := Params + ' -NoAutoUpdate';
  Exec('powershell.exe', Params, '', SW_HIDE, ewWaitUntilTerminated, Code);
  Messages := ReadLog(LogFile);
  CopyFile(LogFile, ExpandConstant('{commonappdata}\KodeWeb Explorer\logs\install.log'), False);
  if Code <> 0 then
    MsgBox('Os arquivos foram copiados, mas o serviço não foi iniciado.' + #13#10#13#10 + Messages + #13#10 +
      'O registro completo está em ' + ExpandConstant('{commonappdata}\KodeWeb Explorer\logs\install.log'), mbError, MB_OK)
  else if Messages <> '' then
    MsgBox(Messages, mbInformation, MB_OK);
end;
