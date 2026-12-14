"""Write at build time the files Zope would otherwise write into the image at
startup, so that the container can run with a read-only root filesystem.

- zope.i18n (zope_i18n_compile_mo_files=true) compiles every locales .po file
  that has no .mo, or an older one, next to it in site-packages.
- Products.MimetypesRegistry pickles freedesktop.org.xml into
  freedesktop.org.xml.bin next to it on first import.

Both only skip the write, with a warning, on a read-only filesystem: without
this, the translations of the .po files without .mo are missing and the mime
types are parsed from the XML on every start. A .po file that does not compile
only gets a warning here too (zope.i18n logs why), as at Zope's startup.

Run with the virtualenv's Python after every install into it (the base image,
and the images that install more packages on top of it):
    /opt/zope/bin/python /opt/zope/bin/precompile-caches.py
"""
import importlib.util
import os
import sys

from zope.i18n.compile import compile_mo_file

root = sys.argv[1] if len(sys.argv) > 1 else sys.prefix

compiled, failed = 0, []
for dirpath, dirnames, filenames in os.walk(root):
    if os.path.basename(dirpath) != "LC_MESSAGES":
        continue
    for name in filenames:
        if name.endswith(".po"):
            domain = name[:-3]
            mo = os.path.join(dirpath, domain + ".mo")
            before = os.path.getmtime(mo) if os.path.exists(mo) else None
            compile_mo_file(domain, dirpath)
            after = os.path.getmtime(mo) if os.path.exists(mo) else None
            if after is None or (before is not None and after == before
                                  and os.path.getmtime(os.path.join(dirpath, name)) > after):
                # zope.i18n logged why (e.g. a syntax error in the .po): Zope
                # would fail the same way at startup, so do not fail the build
                failed.append(os.path.join(dirpath, name))
            elif after != before:
                compiled += 1
print(f"precompile-caches: {compiled} .mo file(s) compiled under {root}")
for f in failed:
    print(f"precompile-caches: WARNING: not compiled (see above): {f}")

# Importing the module writes freedesktop.org.xml.bin; load it by path, so
# that the package (and Zope) is not imported for it
for dirpath, dirnames, filenames in os.walk(root):
    if dirpath.endswith(os.path.join("MimetypesRegistry", "mime_types")) and "smi_mimetypes.py" in filenames:
        spec = importlib.util.spec_from_file_location(
            "smi_mimetypes", os.path.join(dirpath, "smi_mimetypes.py"))
        spec.loader.exec_module(importlib.util.module_from_spec(spec))
        if not os.path.exists(os.path.join(dirpath, "freedesktop.org.xml.bin")):
            sys.exit(f"precompile-caches: {dirpath}/freedesktop.org.xml.bin not written")
        print(f"precompile-caches: {dirpath}/freedesktop.org.xml.bin written")
