#!/usr/bin/env bash
# repare-nextle.sh — corrige 6 défauts de Nextle 0.1, recompile, teste.
# Sauvegarde src/ avant ; restaure automatiquement si la compilation échoue.
set -euo pipefail
P="${1:-$HOME/nextle/nextle}"
cd "$P" || { echo "Projet introuvable : $P"; exit 1; }
[ -f Cargo.toml ] && [ -f src/cli.rs ] && [ -f src/contracts.rs ] && [ -f src/codegen.rs ] || { echo "Ce n'est pas le projet Nextle"; exit 1; }
B="src.bak-$(date +%Y%m%d-%H%M%S)"; cp -a src "$B"; echo "Sauvegarde : $P/$B"

if ! python3 - <<'PY'
import re, sys
def sub1(path, pat, rep, label, flags=re.S):
    s = open(path, encoding="utf-8").read()
    n = len(re.findall(pat, s, flags))
    if n != 1:
        print(f"ECHEC [{label}] : motif trouvé {n} fois dans {path} (attendu 1)"); sys.exit(1)
    s = re.sub(pat, lambda m: rep, s, count=1, flags=flags)
    open(path, "w", encoding="utf-8").write(s); print(f"OK [{label}]")

C, K, G = "src/contracts.rs", "src/cli.rs", "src/codegen.rs"

# 1. Compteur par fonction appelée (contracts.rs)
sub1(C, r"use std::collections::HashMap;\n", """use std::collections::HashMap;

thread_local! {
    /// Nombre de sites d'appel prouvés, par fonction appelée.
    static PROUVEES_PAR_FONCTION: std::cell::RefCell<HashMap<String, usize>> =
        std::cell::RefCell::new(HashMap::new());
}
pub fn reset_prouvees() { PROUVEES_PAR_FONCTION.with(|m| m.borrow_mut().clear()); }
pub fn prouvees_pour(nom: &str) -> usize {
    PROUVEES_PAR_FONCTION.with(|m| m.borrow().get(nom).copied().unwrap_or(0))
}
""", "compteur par fonction")
sub1(C, r"Ok\(Some\(true\)\) => \{\s*\*proven \+= 1;\s*\}",
     "Ok(Some(true)) => {\n                                *proven += 1;\n                                PROUVEES_PAR_FONCTION.with(|m| *m.borrow_mut().entry(cf.name.clone()).or_insert(0) += 1);\n                            }",
     "incrément par fonction")

# 2. Valeurs des arguments dans les messages d'erreur (contracts.rs, scan_expr)
s = open(C, encoding="utf-8").read()
pat = r"(for a in args \{\s*let \(v, _\) = self\.eval\(a, state, 0\)\?;\s*vals\.push\(v\);\s*\})"
if len(re.findall(pat, s, re.S)) != 1: print("ECHEC [détail arguments] : boucle vals"); sys.exit(1)
s = re.sub(pat, lambda m: m.group(1) + """
                        let detail = cf.params.iter().zip(vals.iter())
                            .map(|(p, v)| format!("{} = {}", p.name, v))
                            .collect::<Vec<_>>().join(", ");""", s, count=1, flags=re.S)
open(C, "w", encoding="utf-8").write(s); print("OK [détail arguments]")
sub1(C, r'"la précondition `\{\}` de `\{\}` est FAUSSE pour ces arguments",(\s*)expr_str\(cf\.requires\.as_ref\(\)\.unwrap\(\)\),(\s*)callee(\s*)\)',
     '"la précondition `{}` de `{}` est FAUSSE pour ces arguments ({})",\n                                        expr_str(cf.requires.as_ref().unwrap()),\n                                        callee,\n                                        detail\n                                    )',
     "message FAUSSE")
sub1(C, r'"impossible de prouver la précondition `\{\}` de `\{\}` pour ces arguments",(\s*)expr_str\(cf\.requires\.as_ref\(\)\.unwrap\(\)\),(\s*)callee(\s*)\)',
     '"impossible de prouver la précondition `{}` de `{}` pour ces arguments ({})",\n                                            expr_str(cf.requires.as_ref().unwrap()),\n                                            callee,\n                                            detail\n                                        )',
     "message impossible")

# 3. run/build : compter les appels dans TOUTES les fonctions (cli.rs)
sub1(K, r"let mut proven = 0usize;\s*let mut total_req = 0usize;\s*for f in &functions \{\s*if f\.requires\.is_some\(\) \{\s*total_req \+= 1;\s*proven \+= cks\.check_call_sites\(f\)\.unwrap_or\(0\);\s*\}\s*\}",
     """let mut proven = 0usize;
    for f in &functions {
        proven += cks.check_call_sites(f).unwrap_or(0);
    }""", "compteur run/build")

# 4. check : bilan réel au lieu de « ensures vérifiés » écrit en dur (cli.rs)
sub1(K, r"Ok\(\(\.\., functions\)\) => \{\s*let cks_needed = .*?\);\s*0\s*\}",
     """Ok((_, _, structs, functions)) => {
            let cks = ContractChecker::new(&structs, &functions);
            let nb_req = functions.iter().filter(|f| f.requires.is_some()).count();
            let mut sites = 0usize;
            for f in &functions {
                sites += cks.check_call_sites(f).unwrap_or(0);
            }
            let (mut ens_ok, mut ens_viol, mut ens_inc) = (0usize, 0usize, 0usize);
            for f in functions.iter().filter(|f| f.ensures.is_some()) {
                match cks.check_ensures(f) {
                    Ok(Some(true)) => ens_ok += 1,
                    Ok(Some(false)) => ens_viol += 1,
                    _ => ens_inc += 1,
                }
            }
            if ens_viol > 0 {
                eprintln!("erreur : contrat : {ens_viol} post-condition(s) `ensures` VIOLÉE(S) dans {input}");
                return 1;
            }
            println!(
                "✓ {} : types OK, {nb_req} `requires` ({sites} site(s) d'appel prouvé(s)), `ensures` : {ens_ok} prouvée(s), {ens_inc} non vérifiable(s) automatiquement",
                input
            );
            0
        }""", "bilan check")

# 5. contract : vrai nombre d'appels par fonction + orthographe (cli.rs)
sub1(K, r'let cks = ContractChecker::new\(&structs, &functions\);\n(\s*)println!\("Contrats de \{input\} :"\);',
     """let cks = ContractChecker::new(&structs, &functions);
    crate::contracts::reset_prouvees();
    for g in &functions {
        let _ = cks.check_call_sites(g);
    }
    println!("Contrats de {input} :");""", "comptage contract")
sub1(K, r'let n = cks\.check_call_sites\(&f\.clone\(\)\)\.unwrap_or\(0\);\s*println!\("    requires  \{\{ \{\} \}\}   \[PRUVÉE sur \{n\} site\(s\) d\'appel\]", crate::contracts::expr_str\(r\)\);',
     """let n = crate::contracts::prouvees_pour(&f.name);
                if n == 0 {
                    println!("    requires  {{ {} }}   [aucun appel dans ce fichier : rien à prouver]", crate::contracts::expr_str(r));
                } else {
                    println!("    requires  {{ {} }}   [PROUVÉE sur {n} site(s) d'appel]", crate::contracts::expr_str(r));
                }""", "affichage requires")
s = open(K, encoding="utf-8").read(); n = s.count("PRUVÉE"); s = s.replace("PRUVÉE", "PROUVÉE")
open(K, "w", encoding="utf-8").write(s); print(f"OK [orthographe] {n} remplacement(s)")

# 6. Pile non exécutable (codegen.rs)
sub1(G, r'self\.emit\("    \.text"\);',
     'self.emit("    .section .note.GNU-stack,\\"\\",@progbits");\n        self.emit("    .text");', "note.GNU-stack")
PY
then echo "Patch impossible : restauration de l'original, rien n'est modifié"; rm -rf src; cp -a "$B" src; exit 1; fi

echo "=== Compilation ==="
if ! cargo build --release 2>&1 | tail -25; then :; fi
BIN=target/release/nextle
if [ ! -x "$BIN" ] || [ "$BIN" -ot src/cli.rs ]; then
  echo "ECHEC de compilation : restauration de l'original"; rm -rf src; cp -a "$B" src; exit 1
fi
sha256sum "$BIN"

echo "=== Tests ==="
for f in examples/*.nx; do
  echo "--- check $f"; "$BIN" check "$f"; echo "  code $?"
done 2>&1 || true
echo "--- contract structs.nx"; "$BIN" contract examples/structs.nx || true
echo "--- contract contrats.nx"; "$BIN" contract examples/contrats.nx || true
echo "--- run de chaque exemple (avertissement ld attendu : aucun)"
for f in examples/*.nx; do
  [ "$(basename $f)" = bug_div_zero.nx ] && continue
  echo "--- run $f"; "$BIN" run "$f" 2>&1 | sed 's/^/  /' || true
done
if "$BIN" run examples/hello.nx 2>&1 | grep -q "GNU-stack"; then echo "ECHEC : avertissement ld toujours présent"; else echo "OK : plus d'avertissement ld"; fi
echo
echo "Nouveau binaire : $P/$BIN   (original sauvegardé dans $P/$B)"
