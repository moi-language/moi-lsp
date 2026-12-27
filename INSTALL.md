# Install the standalone Moi language server

Run the installer from this checkout. To match the editor installers, select
the multi-platform preview explicitly. The default stable release may omit
your platform.

On Linux x86_64 or ARM64 and macOS Apple Silicon, run

```sh
MOIS_LSP_VERSION=v1.2.0-beta.1 sh install.sh
"$HOME/.local/bin/mois-lsp" --self-test
```

On Windows x64 or ARM64 with Docker Desktop in Linux mode, run

```powershell
.\install.ps1 -Version v1.2.0-beta.1
& "$HOME\.local\bin\mois-lsp.cmd" --self-test
```

For a native Windows build, use `.\install.ps1 -Platform native -Binary C:\tools\mois-lsp.exe`.
To use a trusted local POSIX build, run `MOIS_LSP_BINARY=/path/to/mois-lsp sh install.sh`.
Choose a different prefix with `PREFIX` or `-Prefix`. Add its `bin` directory
to PATH or set the executable in your editor. Remove the default installation
with `sh uninstall.sh` or `.\install.ps1 -Uninstall` (add `-Platform native`
for a native Windows install).
