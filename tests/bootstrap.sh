#!/bin/sh
# Exercise the same qualified entry and file imports as the real build.
set -eu
cd "$(dirname "$0")/.."
tool=$(command -v "${MOIL:-moil}")
case "$tool" in /*) ;; *) tool="$PWD/$tool";; esac
mkdir -p build
work=$(mktemp -d "$PWD/build/imports.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
unset MOIS_MODULE_MANIFEST
scripts/build-server --index > "$work/exports"
grep -q '^export mois.lsp.FileFacts src/Facts.moi$' "$work/exports"
grep -q '^export mois.lsp.DeclarationSymbol src/AnalysisResult.moi$' "$work/exports"
if grep -Eq 'Analyzer_(project|app|backend)\.moi' "$work/exports"; then
    echo 'Unexpected compiler driver in server imports' >&2
    exit 1
fi
cp moilang.properties "$work/"
cp moilang.properties "$work/moislang.properties"
cd "$work"
mkdir -p src/nested
cat > src/Main.moi <<'MOI'
package mois.lsp
import mois.lsp.Middle
func main(): int { return value() }
MOI
cat > src/Middle.moi <<'MOI'
package mois.lsp
import mois.lsp.nested.Leaf
func value(): int { return Leaf().value() }
MOI
cat > src/nested/Leaf.moi <<'MOI'
package mois.lsp.nested
public class Leaf { public method value(): int { return 42 } }
MOI
cat > src/Unused.moi <<'MOI'
package mois.lsp
import missing.Dependency
class Unused {}
MOI
"$tool" build mois.lsp.Main -o example.mlbc
test -s example.mlbc
"$tool" index mois.lsp.Main > exports
grep -q '^export mois.lsp.nested.Leaf src/nested/Leaf.moi$' exports
# A missing import only becomes an error when its file is reached.
printf 'package mois.lsp\nimport mois.lsp.Unused\nfunc main(): int { return 0 }\n' > src/Main.moi
if "$tool" build mois.lsp.Main -o error.mlbc > error.log 2>&1; then
    echo 'Expected missing import to fail' >&2
    exit 1
fi
grep -q 'missing.Dependency' error.log || { cat error.log; exit 1; }
echo 'PASS Moil import discovery'
