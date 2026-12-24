#!/usr/bin/env python3
"""Vigila si los paquetes de Aurix están atrasados respecto a sus orígenes.

Compara la versión de cada paquete en este repositorio con la de termux-play-store/termux-packages (nuestra base) y la de
termux/termux-packages (que va por delante). No cambia nada: escribe un informe en Markdown y JSON. Actualizar un paquete
lo decide una persona, porque la base de Play tiene parches propios (termux-exec, termux-tools…) que copiar a ciegas
desde Termux rompería; la compilación de «Aurix paquetes» es la que comprueba cada cambio.

Uso:
  vigilar.py --list                          # paquetes vigilados (catálogo + sistema base + seguridad)
  vigilar.py --base DIR --upstream DIR --markdown informe.md --json informe.json
"""
from __future__ import annotations

import argparse
import difflib
import json
import os
import re
import shutil
import sys
from dataclasses import asdict, dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

# Aunque no estén en el catálogo, estos van dentro de casi todo y sus fallos de seguridad importan más.
SECURITY = ["openssl", "libcurl", "openssh", "git", "ca-certificates", "gnupg", "zlib"]

# Paquetes que NO se traen de Termux aunque vaya por delante: la versión de Play es la que funciona en Aurix.
# Solo avisan si la propia base de Play sube de versión.
PINNED = {
    "termux-exec": "Play usa la 1.x (ejecución vía linker64 con targetSdk 36); la 2.x de Termux es para otro método",
    "termux-tools": "versión propia de Play",
}


# ---- Versiones (orden de Debian, como `dpkg --compare-versions`) ----

def _order(c: str) -> int:
    if c == "~":
        return -1
    if c.isdigit():
        return 0
    if c.isalpha():
        return ord(c)
    return ord(c) + 256


def _compare_part(a: str, b: str) -> int:
    i = j = 0
    while i < len(a) or j < len(b):
        diff = 0
        while (i < len(a) and not a[i].isdigit()) or (j < len(b) and not b[j].isdigit()):
            ac = _order(a[i]) if i < len(a) and not a[i].isdigit() else 0
            bc = _order(b[j]) if j < len(b) and not b[j].isdigit() else 0
            if ac != bc:
                return -1 if ac < bc else 1
            if i < len(a) and not a[i].isdigit():
                i += 1
            if j < len(b) and not b[j].isdigit():
                j += 1
        while i < len(a) and a[i] == "0":
            i += 1
        while j < len(b) and b[j] == "0":
            j += 1
        while i < len(a) and a[i].isdigit() and j < len(b) and b[j].isdigit():
            if not diff:
                diff = (a[i] > b[j]) - (a[i] < b[j])
            i += 1
            j += 1
        if i < len(a) and a[i].isdigit():
            return 1
        if j < len(b) and b[j].isdigit():
            return -1
        if diff:
            return diff
    return 0


def _split(v: str) -> tuple[int, str, str]:
    epoch = 0
    if ":" in v:
        e, v = v.split(":", 1)
        epoch = int(e) if e.isdigit() else 0
    if "-" in v:
        upstream, revision = v.rsplit("-", 1)
    else:
        upstream, revision = v, "0"
    return epoch, upstream, revision


def compare_versions(a: str, b: str) -> int:
    """<0 si a < b, 0 si iguales, >0 si a > b (reglas de Debian: época, versión, revisión; «~» va antes que nada)."""
    ea, ua, ra = _split(a)
    eb, ub, rb = _split(b)
    if ea != eb:
        return -1 if ea < eb else 1
    return _compare_part(ua, ub) or _compare_part(ra, rb)


# ---- Lectura de build.sh ----

_ASSIGN = re.compile(r"^TERMUX_PKG_(VERSION|REVISION)=(.*)$", re.M)


def _unquote(value: str) -> str:
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
        return value[1:-1]
    return value


def parse_version(build_sh: str) -> str | None:
    """Versión completa (con época y revisión) o None si depende de variables y hay que mirarla a mano."""
    version = None
    revision = "0"
    for m in _ASSIGN.finditer(build_sh):
        kind, raw = m.group(1), m.group(2)
        if kind == "VERSION":
            if raw.strip().startswith("("):
                # Matriz: la primera es la del paquete principal (python lleva también la de sus módulos).
                rest = build_sh[m.start(2):]
                body = rest[rest.index("(") + 1: rest.index(")")]
                items = [_unquote(x) for x in body.split()]
                raw = items[0] if items else ""
            version = _unquote(raw.split("#", 1)[0])
        else:
            revision = _unquote(raw.split("#", 1)[0]) or "0"
    if not version or "$" in version or "`" in version:
        return None
    if not revision.isdigit():
        return None
    return version if revision == "0" else f"{version}-{revision}"


def package_dir(repo: Path, name: str) -> Path | None:
    for sub in ("packages", "root-packages", "x11-packages"):
        d = repo / sub / name
        if (d / "build.sh").is_file():
            return d
    return None


def folder_fingerprint(d: Path) -> dict[str, bytes]:
    """Contenido de la carpeta del paquete, sin depender de los finales de línea (Windows los cambia al clonar)."""
    out: dict[str, bytes] = {}
    for base, dirs, files in os.walk(d):
        for f in files + dirs:
            p = Path(base) / f
            if p.is_symlink():
                # Se compara a dónde apunta, sin abrirlo: en el clon parcial del flujo el destino (la carpeta de otro
                # paquete) puede no estar. Es también lo que guarda git en Windows, donde el enlace es un archivo.
                out[p.relative_to(d).as_posix()] = os.fsencode(os.readlink(p).replace(os.sep, "/"))
                continue
            if f in dirs:
                continue
            out[p.relative_to(d).as_posix()] = p.read_bytes().replace(b"\r\n", b"\n")
    return out


# Líneas que una subida de versión normal cambia. Si un paquete solo difiere del origen en estas, se actualiza solo.
_BUMP_LINE = re.compile(r"^TERMUX_PKG_(VERSION|REVISION|SHA256|SRCURL)=")


def bump_only(mine: Path, source: Path) -> bool:
    """True si [mine] y [source] solo se diferencian en versión, revisión, hash o URL de descarga (mismos archivos)."""
    a, b = folder_fingerprint(mine), folder_fingerprint(source)
    if a.keys() != b.keys():
        return False
    for name in a:
        if a[name] == b[name]:
            continue
        if name != "build.sh":
            return False
        old = a[name].decode("utf-8", "replace").splitlines()
        new = b[name].decode("utf-8", "replace").splitlines()
        for line in difflib.unified_diff(old, new, lineterm="", n=0):
            if line.startswith(("---", "+++", "@@")):
                continue
            if not _BUMP_LINE.match(line[1:]):
                return False
    return True


# ---- Qué paquetes ----

def watched_packages(root: Path = ROOT) -> list[str]:
    names: list[str] = []
    wf = (root / ".github/workflows/aurix_packages.yml").read_text(encoding="utf-8")
    m = re.search(r"catalog='(\{.*?\})'", wf, re.S)
    if m:
        for group in json.loads(m.group(1)).values():
            names += group.split()
    boot = (root / "scripts/build-bootstraps.sh").read_text(encoding="utf-8")
    names += re.findall(r'PACKAGES\+=\("([A-Za-z0-9.+_-]+)"\)', boot)
    names += SECURITY
    seen: set[str] = set()
    return [n for n in names if not (n in seen or seen.add(n))]


# ---- Informe ----

@dataclass
class Row:
    name: str
    aurix: str | None
    base: str | None
    upstream: str | None
    security: bool
    own_changes: bool = False   # la carpeta no es igual que en la base de Play: la tocó Aurix
    status: str = ""            # al-dia · atrasado · revisar · falta
    source: str = ""            # de dónde conviene traer la versión nueva
    auto: bool = False          # solo cambia la versión: se puede actualizar sin revisión
    notes: list[str] = field(default_factory=list)


def check(name: str, aurix_root: Path, base_root: Path, upstream_root: Path) -> Row:
    mine = package_dir(aurix_root, name)
    base = package_dir(base_root, name)
    up = package_dir(upstream_root, name)
    read = lambda d: parse_version((d / "build.sh").read_text(encoding="utf-8", errors="replace")) if d else None
    row = Row(name, read(mine), read(base), read(up), name in SECURITY)
    if mine is None:
        row.status = "falta"
        row.notes.append("no está en aurix-packages")
        return row
    if base is not None and folder_fingerprint(mine) != folder_fingerprint(base):
        row.own_changes = True
    if row.aurix is None:
        row.status = "revisar"
        row.notes.append("la versión depende de variables")
        return row
    origins = ((row.base, "termux-play-store"),) if name in PINNED else ((row.base, "termux-play-store"), (row.upstream, "termux"))
    candidates = [(v, src) for v, src in origins if v]
    if name in PINNED:
        row.notes.append("fijado: " + PINNED[name])
    newer = [(v, src) for v, src in candidates if compare_versions(v, row.aurix) > 0]
    if not newer:
        row.status = "al-dia"
        return row
    row.status = "atrasado"
    # Preferir la base de Play (lleva sus parches); Termux solo si Play no la tiene todavía.
    best_base = next((v for v, src in newer if src == "termux-play-store"), None)
    row.source = "termux-play-store" if best_base else "termux"
    if row.source == "termux":
        row.notes.append("traer de Termux: revisar los parches de Play")
    if row.own_changes:
        row.notes.append("tiene cambios propios de Aurix")
    if up is None and base is not None:
        row.notes.append("ya no está en Termux")
    origin = base if row.source == "termux-play-store" else up
    row.auto = origin is not None and bump_only(mine, origin)
    if row.auto:
        row.notes.insert(0, "solo versión: automático")
    return row


def apply(rows: list[Row], aurix_root: Path, base_root: Path, upstream_root: Path) -> list[str]:
    """Copia la carpeta del origen sobre la de Aurix en los paquetes automáticos. Devuelve sus nombres."""
    done = []
    for r in rows:
        if r.status != "atrasado" or not r.auto:
            continue
        mine = package_dir(aurix_root, r.name)
        origin = package_dir(base_root if r.source == "termux-play-store" else upstream_root, r.name)
        if mine is None or origin is None:
            continue
        shutil.rmtree(mine)
        shutil.copytree(origin, mine, symlinks=True)
        done.append(r.name)
    return done


def sort_key(r: Row):
    order = {"atrasado": 0, "revisar": 1, "falta": 2, "al-dia": 3}
    return (order.get(r.status, 9), not r.security, r.name)


def markdown(rows: list[Row]) -> str:
    late = [r for r in rows if r.status == "atrasado"]
    sec = [r for r in late if r.security]
    lines = [
        "# Paquetes por actualizar",
        "",
        f"{len(late)} atrasados de {len(rows)} vigilados"
        + (f", **{len(sec)} de seguridad** ({', '.join(r.name for r in sec)})" if sec else "")
        + ". Generado por «Aurix vigilar»; no cambia nada por sí solo.",
        "",
        "Los marcados «solo versión: automático» los actualiza el propio flujo en la rama `aurix/actualizacion-automatica`"
        " y los compila; falta revisar y publicar. Los demás: copiar su carpeta del origen indicado, revisar el cambio,"
        " compilarlo con «Aurix paquetes» (campo *packages*) y publicarlo con «Aurix publicar».",
        "",
        "| Paquete | Aurix | Play | Termux | Estado | Notas |",
        "|---|---|---|---|---|---|",
    ]
    for r in sorted(rows, key=sort_key):
        if r.status == "al-dia":
            continue
        name = f"**{r.name}** 🔒" if r.security else r.name
        status = {"atrasado": f"atrasado → {r.source}", "revisar": "revisar", "falta": "falta"}[r.status]
        lines.append(f"| {name} | {r.aurix or '?'} | {r.base or '—'} | {r.upstream or '—'} | {status} | {'; '.join(r.notes)} |")
    ok = [r.name for r in rows if r.status == "al-dia"]
    if ok:
        lines += ["", f"Al día ({len(ok)}): " + ", ".join(sorted(ok))]
    return "\n".join(lines) + "\n"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--list", action="store_true", help="solo escribe los paquetes vigilados, uno por línea")
    ap.add_argument("--aurix", type=Path, default=ROOT)
    ap.add_argument("--base", type=Path, help="copia de termux-play-store/termux-packages")
    ap.add_argument("--upstream", type=Path, help="copia de termux/termux-packages")
    ap.add_argument("--markdown", type=Path)
    ap.add_argument("--json", type=Path)
    ap.add_argument("--apply", type=Path, metavar="LISTA",
                    help="actualiza los paquetes automáticos y escribe sus nombres en LISTA (uno por línea)")
    args = ap.parse_args(argv)

    names = watched_packages(args.aurix)
    if args.list:
        print("\n".join(names))
        return 0
    if not args.base or not args.upstream:
        ap.error("faltan --base y --upstream")
    rows = [check(n, args.aurix, args.base, args.upstream) for n in names]
    md = markdown(rows)
    if args.markdown:
        args.markdown.write_text(md, encoding="utf-8")
    else:
        sys.stdout.write(md)
    if args.json:
        args.json.write_text(json.dumps([asdict(r) for r in sorted(rows, key=sort_key)], indent=2, ensure_ascii=False), encoding="utf-8")
    if args.apply:
        done = apply(rows, args.aurix, args.base, args.upstream)
        args.apply.write_text("".join(n + "\n" for n in done), encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(main())
