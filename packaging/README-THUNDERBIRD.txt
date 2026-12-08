Sequoia Octopus (`rnp.dll`) for Mozilla Thunderbird on Windows
==============================================================

`rnp.dll` is a drop-in replacement for Mozilla Thunderbird's default OpenPGP
library (RNP), built from upstream `sequoia-octopus-librnp` using the native
Windows CNG cryptographic backend.

Installation Steps
------------------
1. Confirm you are running 64-bit (x86_64) Mozilla Thunderbird
   (Help -> About Mozilla Thunderbird). The architecture MUST match.
2. Back up your Thunderbird profile directory (`%APPDATA%\Thunderbird\Profiles\`)
   before swapping OpenPGP backends.
3. Close Thunderbird completely.
4. Locate Thunderbird's installation directory (typically `C:\Program Files\Mozilla Thunderbird\`).
5. Rename the original `rnp.dll` to `rnp.dll.orig` as a backup.
6. Copy this `rnp.dll` into Thunderbird's installation directory.
7. Start Thunderbird and check Tools -> OpenPGP Key Manager.

Important Caveat
----------------
Mozilla Thunderbird auto-updates overwrite `rnp.dll` with Mozilla's stock DLL.
After Thunderbird updates, repeat steps 3-6 to re-apply Sequoia Octopus.
