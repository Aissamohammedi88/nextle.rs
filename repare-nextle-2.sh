#!/usr/bin/env bash
# repare-nextle-2.sh — avertissements en double + vraie raison d'un ensures non prouvé.
set -euo pipefail
P="${1:-$HOME/nextle/nextle}"
cd "$P" || { echo "Projet introuvable : $P"; exit 1; }
grep -q "PROUVEES_PAR_FONCTION" src/contracts.rs || { echo "Lance d'abord repare-nextle.sh"; exit 1; }
B="src.bak-$(date +%Y%m%d-%H%M%S)"; cp -a src "$B"; echo "Sauvegarde : $P/$B"

if ! python3 - <<'PY'
import re, sys
def sub1(path, pat, rep, label):
    s = open(path, encoding="utf-8").read()
    n = len(re.findall(pat, s, re.S))
    if n != 1:
        print(f"ECHEC [{label}] : motif trouvé {n} fois (attendu 1)"); sys.exit(1)
    s = re.sub(pat, lambda m: rep(m) if callable(rep) else rep, s, count=1, flags=re.S)
    open(path, "w", encoding="utf-8").write(s); print(f"OK [{label}]")
C, K = "src/contracts.rs", "src/cli.rs"

# 1. Interrupteur « silence » pour les passes de comptage supplémentaires
sub1(C, r"pub fn reset_prouvees\(\)", """thread_local! {
    static SILENCE: std::cell::Cell<bool> = std::cell::Cell::new(false);
}
pub fn set_silence(b: bool) { SILENCE.with(|s| s.set(b)); }
fn silence() -> bool { SILENCE.with(|s| s.get()) }
pub fn reset_prouvees()""", "interrupteur silence")
sub1(C, r"if recursive \{\s*eprintln!\((.*?)\);\s*\} else \{",
     lambda m: "if recursive {\n                                    if !silence() {\n                                        eprintln!(" + m.group(1) + ");\n                                    }\n                                } else {",
     "avertissement récursif une seule fois")
for pat, label in [
    (r"(let mut proven = 0usize;\s*for f in &functions \{\s*proven \+= cks\.check_call_sites\(f\)\.unwrap_or\(0\);\s*\})", "silence run/build"),
    (r"(let mut sites = 0usize;\s*for f in &functions \{\s*sites \+= cks\.check_call_sites\(f\)\.unwrap_or\(0\);\s*\})", "silence check"),
    (r"(for g in &functions \{\s*let _ = cks\.check_call_sites\(g\);\s*\})", "silence contract"),
]:
    sub1(K, pat, lambda m: "crate::contracts::set_silence(true);\n    " + m.group(1) + "\n    crate::contracts::set_silence(false);", label)

# 2. Raison exacte quand un ensures n'est pas prouvé
sub1(C, r"(    /// Le corps est-il un `return expr;` unique)", lambda m: """    /// Raison pour laquelle `check_ensures` n'a pas pu conclure.
    pub fn raison_ensures(&self, f: &Function) -> &'static str {
        match self.abstract_exec(f, 2000) {
            Ok(None) => "corps avec boucles ou flot trop complexe",
            Err(_) => "erreur pendant l'interprétation du corps",
            Ok(Some(_)) => "valeurs insuffisantes pour conclure (les entiers peuvent déborder : bornez les paramètres dans requires)",
        }
    }

""" + m.group(1), "fonction raison_ensures")
sub1(K, r'Ok\(None\) => println!\("    ensures   \{\{ \{\} \}\}   \[non vérifiable automatiquement : corps avec boucles\]", crate::contracts::expr_str\(e\)\),',
     'Ok(None) => println!("    ensures   {{ {} }}   [non vérifiable automatiquement : {}]", crate::contracts::expr_str(e), cks.raison_ensures(f)),',
     "affichage raison")
PY
then echo "Patch impossible : restauration, rien n'est modifié"; rm -rf src; cp -a "$B" src; exit 1; fi

echo "=== Compilation ==="
cargo build --release 2>&1 | grep -E "^(error|warning: unused)|Finished" || true
BIN=target/release/nextle
if [ ! -x "$BIN" ] || [ "$BIN" -ot src/cli.rs ]; then
  echo "ECHEC de compilation : restauration"; rm -rf src; cp -a "$B" src; cargo build --release -q || true; exit 1
fi
sha256sum "$BIN"

echo "=== Tests ==="
n=$("$BIN" check examples/fibo.nx 2>&1 | grep -c avertissement || true)
[ "$n" = 2 ] && echo "OK check fibo.nx : $n avertissements (avant : 4)" || echo "ECHEC check fibo.nx : $n avertissements"
n=$("$BIN" run examples/fibo.nx 2>&1 | grep -c avertissement || true)
[ "$n" = 2 ] && echo "OK run fibo.nx : $n avertissements" || echo "ECHEC run fibo.nx : $n avertissements"
"$BIN" contract examples/structs.nx
"$BIN" contract examples/contrats.nx | grep -c "PROUVÉE" | sed 's/^/ensures prouvés dans contrats.nx (attendu 3) : /'
for f in examples/*.nx; do printf '%-26s ' "$f"; "$BIN" check "$f" >/dev/null 2>&1 && echo "check code 0" || echo "check code 1"; done
