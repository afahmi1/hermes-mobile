"""Every Windows script parses, wherever PowerShell 7 is installed (on Windows, Windows PowerShell 5.1 too: the
scheduled tasks run powershell.exe). Behaviour is covered on a Windows host; this catches a broken edit anywhere."""
import shutil
import subprocess
import unittest
from pathlib import Path

WINDOWS = Path(__file__).resolve().parents[1] / "Windows"
PARSE = ("$bad = 0; foreach ($f in $args) { $t = $null; $e = $null; "
         "[void][System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$t, [ref]$e); "
         "foreach ($x in $e) { $bad++; '{0}:{1}: {2}' -f $f, $x.Extent.StartLineNumber, $x.Message } }; exit $bad")


class WindowsScriptsParse(unittest.TestCase):
    def check(self, shell):
        scripts = sorted(str(p) for p in WINDOWS.glob("*.ps1"))
        self.assertTrue(scripts)
        out = subprocess.run([shell, "-NoProfile", "-NonInteractive", "-Command", PARSE, *scripts],
                             capture_output=True, text=True, timeout=120)
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)

    @unittest.skipUnless(shutil.which("pwsh"), "PowerShell 7 (pwsh) is not installed")
    def test_parse_in_powershell_7(self):
        self.check(shutil.which("pwsh"))

    @unittest.skipUnless(shutil.which("powershell.exe"), "Windows PowerShell is not installed")
    def test_parse_in_windows_powershell(self):
        self.check(shutil.which("powershell.exe"))


if __name__ == "__main__":
    unittest.main()
