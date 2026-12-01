#!/usr/bin/env bash
set -euo pipefail
trap 'printf "Link comparison failed at line %s (exit %s)\n" "$LINENO" "$?" >&2' ERR

report_flags=$1
out=/results
(cd /prepared && sha256sum --strict -c git-sources.sha256) > "$out/git-sources-check.log"
work=$(mktemp -d /tmp/ior-link.XXXXXXXX)
unset LDFLAGS LIBS CPPFLAGS
export CFLAGS="$report_flags"
printf 'case\tmake_check\n' > "$out/check-status.tsv"
for variant in original-rados fixed-rados fixed-default; do
    source="$work/$variant/source"
    build="$work/$variant/build"
    log="$out/$variant"
    mkdir -p "$source" "$build" "$log"
    archive=fixed-source.tar
    makefile_hash=9c864ad1bd4fc2998f7ad75455b74605fa67ee9916b595a1f95910c21c08ae98
    rados=--with-rados
    if [[ $variant == original-rados ]]; then
        archive=pr-source.tar
        makefile_hash=22fbece87c3b94f61e90a6050e26827b0fdb754e59c972c0a3f226c33c7cdbf4
    elif [[ $variant == fixed-default ]]; then
        rados=--without-rados
    fi
    tar -xf "/prepared/$archive" -C "$source"
    (
        cd "$source"
        printf '%s  %s\n' "$makefile_hash" src/test/Makefile.am \
            76a88b4f1d2afdcf8730ca5a0a9e719766273441aa596155c07d40743ca2e221 src/option.c \
            | sha256sum --strict -c -
        patch --batch --forward --fuzz=0 -p1 < /prepared/inputs/ior-4.0.0-option-c23-fp.patch
        printf '%s  %s\n' 95d0e2e5e0ce2519eef831181d9cffe690a59e393849a96b88ca86355cbe91a9 src/option.c \
            | sha256sum --strict -c -
    ) > "$log/source-check.log" 2>&1
    (cd "$source" && ./bootstrap) > "$log/bootstrap.log" 2>&1
    (
        cd "$build"
        "$source/configure" --with-mpiio --with-posix --with-hdf5 "$rados"
    ) > "$log/configure.log" 2>&1
    cp "$build/config.log" "$log/config.log"
    make -C "$build" -j2 V=1 > "$log/build.log" 2>&1
    check_code=0
    make -C "$build" -j2 -k V=1 check > "$log/check.log" 2>&1 || check_code=$?
    printf '%s\t%s\n' "$variant" "$check_code" >> "$out/check-status.tsv"
    grep -E 'mpicc .* -o test(lib|example) ' "$log/check.log" > "$log/test-link-commands.txt"
    test "$(wc -l < "$log/test-link-commands.txt")" -eq 2
    packed_rados=0
    if grep -Eq '(^|[[:space:]])-lrados([[:space:]]|$)' "$log/test-link-commands.txt"; then
        packed_rados=1
    fi
    if [[ $variant == original-rados ]]; then
        test "$check_code" -eq 2
        test "$packed_rados" -eq 0
        grep -Fq 'undefined reference to `rados_create' "$log/check.log"
        grep -Fq ': testlib] Error 1' "$log/check.log"
        grep -Fq ': testexample] Error 1' "$log/check.log"
        continue
    fi
    test "$check_code" -eq 0
    cp "$build/src/test/test-suite.log" "$log/test-suite.log"
    grep -Fxq 'PASS: testlib' "$log/check.log"
    grep -Fxq 'PASS: testexample' "$log/check.log"
    grep -Eq '# PASS:[[:space:]]+2$' "$log/test-suite.log"
    grep -Eq '# SKIP:[[:space:]]+0$' "$log/test-suite.log"
    ior="$build/src/ior"
    ldd "$ior" > "$log/ldd.log"
    if [[ $variant == fixed-rados ]]; then
        test "$packed_rados" -eq 1
        test "$(grep -Ec '(^|[[:space:]])-lrados([[:space:]]|$)' "$log/test-link-commands.txt")" -eq 2
        librados=$(awk '$1 == "librados.so.2" && $2 == "=>" {print $3}' "$log/ldd.log")
        test -f "$librados"
        resolved=$(readlink -f "$librados")
        rpm -qf "$resolved" > "$log/librados-package.txt"
        sha256sum "$resolved" > "$log/librados.sha256"
        code=0
        "$ior" -a RADOS -w -b 4k -t 4k -o no-contact > "$log/rados-argument-check.log" 2>&1 || code=$?
        printf '%s\n' "$code" > "$log/rados-argument-exit.txt"
        test "$code" -ne 0
        grep -Fq 'RADOS user must be specified' "$log/rados-argument-check.log"
    else
        test "$packed_rados" -eq 0
    fi
    (cd "$build" && mpirun -n 2 "$ior" -a POSIX -w -r -W -R -F -b 16k -t 4k -o posix-control) \
        > "$log/posix.log" 2>&1
    grep -Eq '^tasks[[:space:]]+: 2$' "$log/posix.log"
    grep -Eq '^aggregate filesize[[:space:]]+: 32768 bytes$' "$log/posix.log"
    grep -Eq '^Finished[[:space:]]+:' "$log/posix.log"
done
printf '%s\n' 'Compared make check with real librados, with and without the conditional linker flag.'
