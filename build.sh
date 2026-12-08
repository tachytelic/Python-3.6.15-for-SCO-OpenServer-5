#!/bin/sh
# Build Python 3.6.15 natively on SCO OpenServer 5.0.7.
#
# Run this script ON the SCO machine, in a writable directory.
#
# Required:
#   GCC 3.4 or later (the SCO native 2.95.3 is C89-only and won't build
#       Python 3 — full C99 support is needed). Set CC and put it on PATH
#       before running this script, or override via the GCC env var.
#   /usr/gnu/bin/{gmake,gtar}, /usr/bin/patch, /bin/{sed,gunzip}
#   wget or curl, OR drop Python-3.6.15.tgz next to this script
#   Static OpenSSL 1.0.2 at /usr/local/lib/{libssl,libcrypto}.a
#       with headers at /usr/local/include/openssl/.  (For TLS support.
#       SCO's stock OpenSSL 0.9.7 is too old — Python 3.6 needs 1.0.x.)
#
# Output: ./py_install/ — a relocatable Python install.

set -e

SCRIPT_DIR=`cd \`dirname "$0"\` && pwd`
VERSION=3.6.15
TARBALL=Python-${VERSION}.tgz
SRCDIR=Python-${VERSION}

# If you already have a C99 gcc on PATH, set CC=gcc and skip the next block.
# Otherwise tell the script where it lives via GCC env var:
#   GCC=/path/to/your/gcc-3.4 ./build.sh
if [ -n "$GCC" ]; then
    CC="$GCC"
fi
CC="${CC:-gcc}"
export CC

PATH=/usr/gnu/bin:/usr/ccs/bin:/usr/bin:/bin
export PATH

# Sanity check: refuse to start if the chosen gcc is too old.
gcc_ver=`$CC -dumpversion 2>/dev/null`
case "$gcc_ver" in
    2.*)
        echo "ERROR: $CC is GCC $gcc_ver — too old (C89 only)." >&2
        echo "       Python 3.6 needs GCC 3.4+ for full C99 support." >&2
        echo "       Set GCC=/path/to/newer/gcc before running." >&2
        exit 1 ;;
esac
echo "Using $CC (GCC $gcc_ver)"

if [ ! -f "$TARBALL" ]; then
    echo "Fetching $TARBALL..."
    if which wget >/dev/null 2>&1; then
        wget --no-check-certificate "https://www.python.org/ftp/python/${VERSION}/${TARBALL}"
    elif which curl >/dev/null 2>&1; then
        curl -kLO "https://www.python.org/ftp/python/${VERSION}/${TARBALL}"
    else
        echo "ERROR: no wget or curl. Drop $TARBALL next to this script." >&2
        exit 1
    fi
fi

if [ ! -d "$SRCDIR" ]; then
    echo "Unpacking $TARBALL..."
    gtar xzf "$TARBALL"
fi

echo "Applying SCO compatibility patches..."
cd "$SRCDIR"
if [ -f .sco_patched ]; then
    echo "  (already applied — skipping)"
else
    patch -p1 < "$SCRIPT_DIR/patches/python-${VERSION}-sco.patch"
    touch .sco_patched
fi

# Optional: SQLite. setup.py auto-detects /usr/local/include/sqlite3.h +
# libsqlite3.a/.so. Warn (don't fail) if absent so users know why the
# sqlite3 module won't be there.
if [ ! -f /usr/local/lib/libsqlite3.a ] && [ ! -f /usr/local/lib/libsqlite3.so ]; then
    echo "NOTE: no libsqlite3.a or libsqlite3.so at /usr/local/lib/."
    echo "      The 'sqlite3' Python module will be skipped."
    echo "      To enable: build SQLite from the amalgamation with"
    echo "        gcc -O2 -DSQLITE_THREADSAFE=0 -DSQLITE_OMIT_LOAD_EXTENSION \\"
    echo "          -c sqlite3.c -o sqlite3.o"
    echo "        ar rcs /usr/local/lib/libsqlite3.a sqlite3.o"
    echo "        cp sqlite3.h /usr/local/include/"
    echo "      Use /usr/gnu/bin/gcc (2.95.3) for the SQLite build —"
    echo "      GCC 3.4.6 trips on its syscall table."
fi

echo "Configuring..."
CFLAGS="-O2 -std=gnu99" \
CPPFLAGS="-I/usr/local/include -I/usr/local/ssl/include" \
LDFLAGS="-L/usr/local/lib -L/usr/local/ssl/lib" \
./configure --prefix="$SCRIPT_DIR/py_install" --without-pymalloc --without-threads

# Four post-configure tweaks:
# 1. Disable HAVE_KQUEUE — SCO has <sys/event.h> from some package but the
#    kqueue API is incomplete; without this, Modules/selectmodule.c won't
#    compile and the select extension is silently dropped.
# 2. Replace -std=c99 with -std=gnu99 — strict C99 mode hides POSIX
#    declarations like struct sigaction on SCO's headers.
# 3. Disable HAVE_WCSFTIME. configure finds wcsftime() in OpenServer's libc
#    and time_strftime() then uses it in place of strftime(). SCO's
#    wcsftime returns 0 for most real format strings, and CPython turns a 0
#    return into an empty string with no error, so time.strftime and
#    datetime.strftime silently produce nothing: "%Y" gives "2026" but
#    "%Y-%m-%d" and "%H:%M" both give "". The same formats against the same
#    struct tm are correct through strftime, so this is wcsftime alone.
#    CPython already does exactly this for Windows in
#    Modules/timemodule.c, for a narrower wcsftime fault.
# 4. Inject SCO clock shim into pyconfig.h — Python 3.6 uses
#    clock_gettime/clock_getres/clockid_t which SCO doesn't provide.
#    Pair this with the implementation appended to Python/pytime.c
#    by the patch above.
echo "Post-configure tweaks..."
sed "s|^#define HAVE_KQUEUE 1\$|/* #undef HAVE_KQUEUE */|" pyconfig.h > pyconfig.h.new
mv pyconfig.h.new pyconfig.h
sed "s|^#define HAVE_WCSFTIME 1\$|/* #undef HAVE_WCSFTIME */|" pyconfig.h > pyconfig.h.new
mv pyconfig.h.new pyconfig.h
sed "s|-std=c99|-std=gnu99|g" Makefile > Makefile.new
mv Makefile.new Makefile

# Inject SCO time shim before the Py_PYCONFIG_H end guard.
END_LINE=`grep -n '^#endif /\*Py_PYCONFIG_H\*/' pyconfig.h | head -1 | cut -d: -f1`
if [ -n "$END_LINE" ]; then
    BEFORE_END=`expr $END_LINE - 1`
    head -$BEFORE_END pyconfig.h > pyconfig.h.new
    cat >> pyconfig.h.new <<EOF

/* SCO clock shim (impl: Python/pytime.c, appended by the SCO patch). */
#ifdef SCO5
#ifndef _SCO_TIME_SHIM_DEFINED
#define _SCO_TIME_SHIM_DEFINED
struct timespec;
typedef int clockid_t;
#define CLOCK_REALTIME  0
#define CLOCK_MONOTONIC 1
extern int clock_gettime(clockid_t, struct timespec *);
extern int clock_getres(clockid_t, struct timespec *);
#define HAVE_CLOCK_GETTIME 1
#define HAVE_CLOCK_GETRES 1
#endif
#endif

#endif /*Py_PYCONFIG_H*/
EOF
    mv pyconfig.h.new pyconfig.h
fi

echo "Compiling (long — go make tea)..."
gmake

echo "Installing to $SCRIPT_DIR/py_install/..."
# umask 022, because root's default here is 0077 and the install copies what
# it stats.  Without this the byte-compiled .pyc files land mode 0600 and the
# __pycache__ directories 0700, so every user but root silently gets no
# bytecode cache at all.
umask 022
gmake -s install || true   # ensurepip step may fail (urandom-related); install itself is OK

echo "Stripping binaries..."
strip "$SCRIPT_DIR/py_install/bin/python3.6" 2>/dev/null || true
find "$SCRIPT_DIR/py_install" -name "*.so" -exec strip {} \; 2>/dev/null

# Byte-compile the standard library.  gmake install does this itself, but on
# this platform its compileall step can die part way through with SIGSEGV, at
# a different point on each run, and gmake install then reports an error and
# leaves the tree only partly compiled.  The same happens with the published
# 3.6.15 binary on the same input, so it is the platform and not this build;
# the published tarball came out complete at the plain level regardless, and
# about seven tenths complete at the two optimised levels, but a rebuild is
# not so lucky, and the previous commit message overstated that.  A missing
# .pyc is
# not fatal, since the interpreter writes one on first import, but it makes a
# fresh install slow to start and caches nothing at all where the install
# directory is read only.  compileall skips what is already done, so each
# pass resumes where the last one stopped: loop until a pass adds nothing.
echo "Byte-compiling the standard library..."
PYLIB="$SCRIPT_DIR/py_install/lib/python3.6"
for opt in "" -O -OO; do
    n=0
    while [ $n -lt 12 ]; do
        before=`find "$PYLIB" -name "*.pyc" | wc -l`
        "$SCRIPT_DIR/py_install/bin/python3" $opt -m compileall -q "$PYLIB" \
            > /dev/null 2>&1 || true
        after=`find "$PYLIB" -name "*.pyc" | wc -l`
        n=`expr $n + 1`
        if [ "$before" = "$after" ]; then
            break
        fi
    done
done
rm -f core
echo "  `find "$PYLIB" -name '*.pyc' | wc -l` .pyc files for `find "$PYLIB" -name '*.py' | wc -l` sources"

# Belt and braces on the modes, in case the umask above was overridden.  Add
# read for group and other without touching any execute bit, so binaries and
# directories keep theirs.  Two lib2to3 grammar pickles are written at first
# use and land 0600 the same way the .pyc files do.
find "$SCRIPT_DIR/py_install" -type d -exec chmod go+rx {} \; 2>/dev/null
find "$SCRIPT_DIR/py_install" -type f -exec chmod go+r {} \; 2>/dev/null

# Wire up an HTTPS-capable CA bundle.
# OpenSSL's compile-time default cafile is /usr/local/ssl/cert.pem (where
# Python's `ssl` module looks). If you've already installed the curl-sco
# package, Mozilla's bundle lives at /usr/local/etc/ssl/cert.pem — we just
# symlink it into the OpenSSL-default location so HTTPS works out of the box.
# Skip silently if the user already has something at /usr/local/ssl/cert.pem.
if [ ! -e /usr/local/ssl/cert.pem ] && [ -f /usr/local/etc/ssl/cert.pem ]; then
    if mkdir -p /usr/local/ssl/certs 2>/dev/null && \
       ln -s /usr/local/etc/ssl/cert.pem /usr/local/ssl/cert.pem 2>/dev/null; then
        echo "Linked CA bundle: /usr/local/ssl/cert.pem -> /usr/local/etc/ssl/cert.pem"
    fi
fi
if [ ! -e /usr/local/ssl/cert.pem ]; then
    echo
    echo "WARNING: no CA bundle at /usr/local/ssl/cert.pem"
    echo "  HTTPS verification will fail until you provide one. Either:"
    echo "    1. Install the curl-sco package (provides /usr/local/etc/ssl/cert.pem),"
    echo "       then re-run this script — it'll add the symlink."
    echo "    2. Drop a Mozilla CA bundle at /usr/local/ssl/cert.pem yourself."
    echo "    3. Set SSL_CERT_FILE in your environment per-invocation."
fi

ls -l "$SCRIPT_DIR/py_install/bin/python3"
echo
echo "Built: $SCRIPT_DIR/py_install/"
echo "Test it: $SCRIPT_DIR/py_install/bin/python3 --version"
echo
echo "To package, matching the layout of the published tarball:"
echo "  mv py_install install && gtar czf python-${VERSION}-sco.tar.gz install"
