"""Pruebas del vigilante (sin red):  python -m unittest discover -s scripts/aurix-repo -p "test_*.py" """
import os
import tempfile
import unittest
from pathlib import Path

from vigilar import apply, check, compare_versions, markdown, parse_version, watched_packages


def pkg(repo: Path, name: str, build_sh: str, extra: dict | None = None) -> None:
    d = repo / "packages" / name
    d.mkdir(parents=True, exist_ok=True)
    # Bytes tal cual: write_text en Windows convertiría los saltos de línea y falsearía la prueba de CRLF.
    (d / "build.sh").write_bytes(build_sh.encode("utf-8"))
    for f, body in (extra or {}).items():
        (d / f).write_bytes(body.encode("utf-8"))


class VersionTests(unittest.TestCase):
    def test_debian_order(self):
        self.assertLess(compare_versions("24.18.0", "24.22.3"), 0)
        self.assertLess(compare_versions("1.2.9", "1.2.10"), 0)          # números, no texto
        self.assertGreater(compare_versions("1:3.0", "3.6.5"), 0)          # la época manda
        self.assertLess(compare_versions("1.0~rc1", "1.0"), 0)             # «~» va antes
        self.assertLess(compare_versions("8.5.1", "8.5.1-1"), 0)           # revisión
        self.assertEqual(compare_versions("4.0.7", "4.0.7-0"), 0)
        self.assertGreater(compare_versions("9.2.1400", "9.2.1200"), 0)
        self.assertLess(compare_versions("1.0a", "1.0b"), 0)


class ParseTests(unittest.TestCase):
    def test_forms_seen_in_termux(self):
        self.assertEqual(parse_version('TERMUX_PKG_VERSION=24.18.0\nTERMUX_PKG_REVISION=1\n'), "24.18.0-1")
        self.assertEqual(parse_version('TERMUX_PKG_VERSION="3:1.27.2"\n'), "3:1.27.2")
        self.assertEqual(parse_version("TERMUX_PKG_VERSION=1:3.6.5\n"), "1:3.6.5")
        self.assertEqual(parse_version('TERMUX_PKG_VERSION=(\n\t3.14.2\n\t2.0\n)\nTERMUX_PKG_REVISION="2"\n'), "3.14.2-2")
        self.assertEqual(parse_version('TERMUX_PKG_VERSION="1.0" # comentario\n'), "1.0")

    def test_variables_cannot_be_resolved(self):
        self.assertIsNone(parse_version('_V=1\nTERMUX_PKG_VERSION="${_V}.2"\n'))
        self.assertIsNone(parse_version("TERMUX_PKG_SRCURL=x\n"))


class CheckTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.aurix, self.base, self.up = root / "a", root / "b", root / "u"

    def tearDown(self):
        self.tmp.cleanup()

    def test_prefers_play_base_when_it_has_the_new_version(self):
        pkg(self.aurix, "vim", "TERMUX_PKG_VERSION=9.2.1200\n")
        pkg(self.base, "vim", "TERMUX_PKG_VERSION=9.2.1300\n")
        pkg(self.up, "vim", "TERMUX_PKG_VERSION=9.2.1400\n")
        r = check("vim", self.aurix, self.base, self.up)
        self.assertEqual((r.status, r.source), ("atrasado", "termux-play-store"))
        self.assertTrue(r.own_changes)  # la carpeta ya no es igual que la base

    def test_only_termux_has_it_warns_about_play_patches(self):
        pkg(self.aurix, "php", "TERMUX_PKG_VERSION=8.5.1\n")
        pkg(self.base, "php", "TERMUX_PKG_VERSION=8.5.1\n")
        pkg(self.up, "php", "TERMUX_PKG_VERSION=8.5.13\n")
        r = check("php", self.aurix, self.base, self.up)
        self.assertEqual((r.status, r.source), ("atrasado", "termux"))
        self.assertFalse(r.own_changes)
        self.assertIn("parches de Play", " ".join(r.notes))

    def test_line_endings_do_not_count_as_own_changes(self):
        pkg(self.aurix, "jq", "TERMUX_PKG_VERSION=1.8\r\nTERMUX_PKG_DEPENDS=x\r\n")
        pkg(self.base, "jq", "TERMUX_PKG_VERSION=1.8\nTERMUX_PKG_DEPENDS=x\n")
        pkg(self.up, "jq", "TERMUX_PKG_VERSION=1.8\n")
        r = check("jq", self.aurix, self.base, self.up)
        self.assertEqual(r.status, "al-dia")
        self.assertFalse(r.own_changes)

    def test_extra_patch_is_an_own_change(self):
        pkg(self.aurix, "bash", "TERMUX_PKG_VERSION=5.3\n", {"aurix.patch": "x"})
        pkg(self.base, "bash", "TERMUX_PKG_VERSION=5.3\n")
        pkg(self.up, "bash", "TERMUX_PKG_VERSION=5.3\n")
        self.assertTrue(check("bash", self.aurix, self.base, self.up).own_changes)

    def test_pinned_package_ignores_termux(self):
        pkg(self.aurix, "termux-exec", "TERMUX_PKG_VERSION=1.9\n")
        pkg(self.base, "termux-exec", "TERMUX_PKG_VERSION=1.9\n")
        pkg(self.up, "termux-exec", "TERMUX_PKG_VERSION=1:2.5.0\n")
        r = check("termux-exec", self.aurix, self.base, self.up)
        self.assertEqual(r.status, "al-dia")
        pkg(self.base, "termux-exec", "TERMUX_PKG_VERSION=1.10\n")  # si Play la sube, sí avisa
        r = check("termux-exec", self.aurix, self.base, self.up)
        self.assertEqual((r.status, r.source), ("atrasado", "termux-play-store"))

    def test_version_only_change_is_automatic_and_applied(self):
        old = 'TERMUX_PKG_VERSION="1.3.2"\nTERMUX_PKG_SHA256=aaa\nTERMUX_PKG_DEPENDS="libc"\n'
        new = 'TERMUX_PKG_VERSION="1.4"\nTERMUX_PKG_REVISION=1\nTERMUX_PKG_SHA256=bbb\nTERMUX_PKG_DEPENDS="libc"\n'
        pkg(self.aurix, "zlib", old)
        pkg(self.base, "zlib", old)
        pkg(self.up, "zlib", new)
        r = check("zlib", self.aurix, self.base, self.up)
        self.assertTrue(r.auto)
        self.assertEqual(apply([r], self.aurix, self.base, self.up), ["zlib"])
        self.assertEqual((self.aurix / "packages/zlib/build.sh").read_text(encoding="utf-8"), new)

    def test_other_changes_need_a_person(self):
        old = 'TERMUX_PKG_VERSION="1"\nTERMUX_PKG_DEPENDS="a"\n'
        pkg(self.aurix, "x", old)
        pkg(self.base, "x", old)
        pkg(self.up, "x", 'TERMUX_PKG_VERSION="2"\nTERMUX_PKG_DEPENDS="a, b"\n')  # dependencia nueva
        pkg(self.aurix, "y", old)
        pkg(self.base, "y", old)
        pkg(self.up, "y", 'TERMUX_PKG_VERSION="2"\nTERMUX_PKG_DEPENDS="a"\n', {"fix.patch": "x"})  # parche nuevo
        rows = [check(n, self.aurix, self.base, self.up) for n in ("x", "y")]
        self.assertEqual([r.auto for r in rows], [False, False])
        self.assertEqual(apply(rows, self.aurix, self.base, self.up), [])
        self.assertEqual((self.aurix / "packages/x/build.sh").read_text(encoding="utf-8"), old)

    def test_links_to_folders_that_are_not_there_are_compared_without_opening_them(self):
        # procps/hsearch apunta a otro paquete que el clon parcial del flujo no trae: antes se detenía todo.
        for root in (self.aurix, self.base, self.up):
            pkg(root, "procps", "TERMUX_PKG_VERSION=%s\n" % (2 if root is self.up else 1))
            try:
                os.symlink("../otro/hsearch", root / "packages/procps/hsearch")
            except OSError:
                self.skipTest("este sistema no deja crear enlaces simbólicos")
        r = check("procps", self.aurix, self.base, self.up)
        self.assertFalse(r.own_changes)
        self.assertTrue(r.auto)
        self.assertEqual(apply([r], self.aurix, self.base, self.up), ["procps"])
        self.assertTrue((self.aurix / "packages/procps/hsearch").is_symlink())

    def test_missing_and_unparseable(self):
        self.assertEqual(check("nada", self.aurix, self.base, self.up).status, "falta")
        pkg(self.aurix, "raro", 'TERMUX_PKG_VERSION="${X}"\n')
        self.assertEqual(check("raro", self.aurix, self.base, self.up).status, "revisar")

    def test_report_puts_security_first_and_hides_up_to_date(self):
        pkg(self.aurix, "openssl", "TERMUX_PKG_VERSION=1:3.6.5\n")
        pkg(self.up, "openssl", "TERMUX_PKG_VERSION=1:3.6.6\n")
        pkg(self.aurix, "zip", "TERMUX_PKG_VERSION=3.0\n")
        pkg(self.up, "zip", "TERMUX_PKG_VERSION=3.1\n")
        pkg(self.aurix, "jq", "TERMUX_PKG_VERSION=1.8\n")
        pkg(self.up, "jq", "TERMUX_PKG_VERSION=1.8\n")
        rows = [check(n, self.aurix, self.base, self.up) for n in ("zip", "jq", "openssl")]
        md = markdown(rows)
        self.assertLess(md.index("openssl"), md.index("| zip"))
        self.assertIn("2 atrasados de 3", md)
        self.assertIn("**1 de seguridad**", md)
        self.assertNotIn("| jq", md)
        self.assertIn("Al día (1): jq", md)


class ListTests(unittest.TestCase):
    def test_reads_catalog_bootstrap_and_security_from_this_repo(self):
        names = watched_packages()
        for expected in ("vim", "nodejs-lts", "coreutils", "termux-exec", "openssl", "rust-analyzer", "kotlin", "gradle", "dart"):
            self.assertIn(expected, names)
        self.assertEqual(len(names), len(set(names)))


if __name__ == "__main__":
    unittest.main()
