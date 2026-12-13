#!/usr/bin/env python3
"""Build and sign the OpenShell VM driver on Apple Silicon."""

from pathlib import Path
import runpy


if __name__ == '__main__':
    script = Path(__file__).with_name('build-openshell-driver.py')
    runpy.run_path(str(script))['main'](macos_only=True)
