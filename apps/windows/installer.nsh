; A running server locks its own files. Ending it closes its terminals, so ask first.
!macro customInit
  nsExec::ExecToStack 'cmd /c tasklist /FI "IMAGENAME eq zurafa-daemon.exe" | find /I "zurafa-daemon.exe"'
  Pop $0
  Pop $1
  ${If} $0 == 0
    ${If} ${Cmd} `MessageBox MB_OKCANCEL|MB_ICONEXCLAMATION "Zurafa's server is running. Installing ends it and closes its terminals." /SD IDOK IDCANCEL`
      Abort
    ${EndIf}
    nsExec::Exec 'taskkill /F /T /IM zurafa-daemon.exe'
  ${EndIf}
!macroend
!macro customUnInit
  nsExec::Exec 'taskkill /F /T /IM zurafa-daemon.exe'
!macroend
