#!/bin/bash
# electron-builder 26.18.0's templates/linux/after-remove.tpl, with Zurafa's lines at the end. A custom script replaces
# the default, so re-diff this against node_modules/app-builder-lib/templates/linux/ when electron-builder is upgraded.
# Every ${...} here is an electron-builder macro; Zurafa's own shell lines use plain $name.

# Delete the link to the binary
# update-alternatives --remove <name> <path>: 'path' must be the registered alternative binary,
# not the generic symlink — see https://man7.org/linux/man-pages/man1/update-alternatives.1.html
if type update-alternatives >/dev/null 2>&1; then
    update-alternatives --remove '${executable}' '/opt/${sanitizedProductName}/${executable}'
else
    rm -f '/usr/bin/${executable}'
fi

APPARMOR_PROFILE_DEST='/etc/apparmor.d/${executable}'

# Remove and unload apparmor profile.
if [ -f "$APPARMOR_PROFILE_DEST" ]; then
  # Unload the profile from the running kernel before deleting the file so the
  # policy is not left enforced until the next reboot.  Mirror the chroot guard
  # used in the after-install script — live AppArmor operations are not
  # meaningful inside a chroot.
  # https://wiki.debian.org/AppArmor/HowToUse
  if apparmor_status --enabled > /dev/null 2>&1; then
    if ! { [ -x '/usr/bin/ischroot' ] && /usr/bin/ischroot; } && hash apparmor_parser 2>/dev/null; then
      apparmor_parser --remove "$APPARMOR_PROFILE_DEST" || true
    fi
  fi
  rm -f "$APPARMOR_PROFILE_DEST"
fi

# Zurafa: on removal (not on upgrade) drop the CLI links and end the daemon, as the Windows uninstaller does.
if [ "$1" = remove ] || [ "$1" = purge ]; then
  for name in zurafa zurafa-orch; do
    case "$(readlink "/usr/bin/$name")" in /opt/Zurafa/*) rm -f "/usr/bin/$name" ;; esac
  done
  pkill -f '^/opt/Zurafa/resources/zurafa/bin/zurafa-daemon' || true
fi
