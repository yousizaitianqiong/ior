#!/usr/bin/env bash
set -euo pipefail
trap 'printf "Validation failed at line %s (exit %s)\n" "$LINENO" "$?" >&2' ERR

out=/results
export LC_ALL=C

(cd /prepared/inputs && sha256sum --strict -c ../inputs.sha256) > "$out/inputs-check.log"
zypper --non-interactive --gpg-auto-import-keys refresh > "$out/repos.log" 2>&1
zypper --non-interactive install --no-recommends \
    gcc gcc15 make autoconf automake rpm-build rpm-config-SUSE binutils diffutils findutils patch tar gzip \
    cpio xz zstd chrpath pkgconf openmpi5-devel openmpi5-macros-devel \
    hdf5-openmpi5-devel librados-devel zlib-devel > "$out/packages.log" 2>&1
rpm -qa --qf '%{NAME} %{VERSION}-%{RELEASE} %{ARCH}\n' | sort > "$out/installed-packages.txt"
cp /etc/os-release "$out/os-release"

rpm --eval '%{setup_openmpi}' > "$out/setup-openmpi.sh"
test -s "$out/setup-openmpi.sh"
set +u
source "$out/setup-openmpi.sh"
set -u
export OMPI_CC=/usr/bin/gcc-15 CC=mpicc
export OMPI_ALLOW_RUN_AS_ROOT=1 OMPI_ALLOW_RUN_AS_ROOT_CONFIRM=1
report_flags='-O2 -Wall -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3 -fstack-protector-strong -funwind-tables -fasynchronous-unwind-tables -fstack-clash-protection -Werror=return-type -flto=auto -g'
{
    gcc-15 --version
    mpicc --showme:command
    mpirun --version
    printf '' | mpicc -dM -E -x c - | grep -E '^#define (__STDC_VERSION__|__GNUC__|__GNUC_MINOR__) '
    rpm -qf /usr/include/rados/librados.h
    rpm -q librados-devel hdf5-openmpi5-devel openmpi5-devel rpm-build
    printf 'Package build CFLAGS: %s\n' "$report_flags"
    rpm --eval '%{optflags}'
} > "$out/toolchain.log" 2>&1
grep -Fxq '#define __GNUC__ 15' "$out/toolchain.log"
grep -Fxq '#define __STDC_VERSION__ 202311L' "$out/toolchain.log"

if [[ ${1:-} == verify-link ]]; then
    exec /bin/bash /validation/verify-link.sh "$report_flags"
fi

build_parent=$(mktemp -d /tmp/ior-rpm.XXXXXXXX)
printf 'case\trpmbuild\n' > "$out/build-status.tsv"
for variant in packaged unpatched-rados patched-rados; do
    topdir="$build_parent/$variant"
    case_out="$out/$variant"
    mkdir -p "$case_out" "$topdir"/{BUILD,RPMS,SOURCES,SPECS,SRPMS}
    cp /prepared/inputs/ior-{4.0.0.tar.gz,4.0.0-option-c23-fp.patch,rados-backport.patch} "$topdir/SOURCES/"
    cp "/prepared/inputs/$variant/ior.spec" "$topdir/SPECS/ior.spec"
    build_code=0
    CFLAGS="$report_flags" rpmbuild -bb --noclean --define "_topdir $topdir" --define '_smp_mflags -j2' \
        "$topdir/SPECS/ior.spec" > "$case_out/rpmbuild.log" 2>&1 || build_code=$?
    printf '%s\t%s\n' "$variant" "$build_code" >> "$out/build-status.tsv"
    grep -F 'mpicc -DHAVE_CONFIG_H' "$case_out/rpmbuild.log" > "$case_out/compile-commands.log"
    grep -Fq -- "$report_flags" "$case_out/compile-commands.log"
    mapfile -t config_logs < <(find "$topdir/BUILD" -type f -name config.log -print)
    if [[ ${#config_logs[@]} != 1 ]]; then
        printf '%s: expected one config.log after rpmbuild; found %s\n' "$variant" "${#config_logs[@]}" >&2
        exit 1
    fi
    build_dir=$(dirname "${config_logs[0]}")
    cp "${config_logs[0]}" "$case_out/config.log"
    (cd "$build_dir" && sha256sum --strict -c "/prepared/inputs/$variant/source.sha256") > "$case_out/source-check.log"
    grep -E '^([+][[:space:]]+.*configure|[[:space:]]*mpicc .*-(c|o) .*aiori-RADOS[.c]|.*aiori-RADOS[.]c:[0-9]+:.*error:)' \
        "$case_out/rpmbuild.log" > "$case_out/rados-build-excerpt.log" || true
    if [[ $variant == unpatched-rados ]]; then
        test "$build_code" -ne 0
        grep -Eq 'aiori-RADOS[.]c:[0-9]+:[0-9]+: error:.*incompatible pointer type' "$case_out/rpmbuild.log"
        continue
    fi
    test "$build_code" -eq 0
    mapfile -t rpms < <(find "$topdir/RPMS" -type f -name 'ior-[0-9]*.x86_64.rpm' -print)
    test "${#rpms[@]}" -eq 1
    rpm_file=${rpms[0]}
    rpm -qpl "$rpm_file" > "$case_out/rpm-files.txt"
    rpm -qpR "$rpm_file" > "$case_out/rpm-requires.txt"
    mkdir "$case_out/rpm"
    cp "$rpm_file" "$case_out/rpm/"
    install_dir="$topdir/extracted"
    mkdir "$install_dir"
    (cd "$install_dir" && rpm2cpio "$rpm_file" | cpio --extract --make-directories --quiet)
    ior="$install_dir/usr/bin/ior"
    test -x "$ior"
    ldd "$ior" > "$case_out/ldd.txt"
    if grep -q 'not found' "$case_out/ldd.txt"; then
        printf '%s: missing shared library\n' "$variant" >&2
        exit 1
    fi
    readelf -d "$ior" > "$case_out/elf-dynamic.txt"
    help_code=0
    "$ior" --help > "$case_out/help.log" 2>&1 || help_code=$?
    printf '%s\n' "$help_code" > "$case_out/help-exit.txt"
    test "$help_code" -eq 1
    grep -Eq '^Synopsis .*[/]ior$' "$case_out/help.log"
    (cd "$build_dir" && make -j2 check) > "$case_out/check.log" 2>&1
    cp "$build_dir/src/test/test-suite.log" "$case_out/test-suite.log"
    grep -Eq '# PASS:[[:space:]]+2$' "$case_out/test-suite.log"
    grep -Eq '# SKIP:[[:space:]]+0$' "$case_out/test-suite.log"
    grep -Eq '# FAIL:[[:space:]]+0$' "$case_out/test-suite.log"
    (cd "$topdir" && mpirun -n 2 "$ior" -a POSIX -w -r -W -R -F -b 16k -t 4k -o posix-control) \
        > "$case_out/posix.log" 2>&1
    grep -Eq '^(Summary of all tests|Finished)' "$case_out/posix.log"
    if [[ $variant == patched-rados ]]; then
        grep -Eq 'librados[.]so[.]2' "$case_out/rpm-requires.txt"
        grep -Eq 'API for I/O \[[^]]*RADOS' "$case_out/help.log"
        rados_library=$(awk '$1 == "librados.so.2" && $2 == "=>" {print $3}' "$case_out/ldd.txt")
        test -f "$rados_library"
        rpm -qf "$(readlink -f "$rados_library")" > "$case_out/rados-library-package.txt"
        sha256sum "$(readlink -f "$rados_library")" > "$case_out/rados-library.sha256"
        rados_code=0
        "$ior" -a RADOS -w -b 4k -t 4k -o argument-validation > "$case_out/rados-argument-check.log" 2>&1 || rados_code=$?
        printf '%s\n' "$rados_code" > "$case_out/rados-argument-exit.txt"
        test "$rados_code" -ne 0
        grep -Fq 'RADOS user must be specified' "$case_out/rados-argument-check.log"
    elif grep -Eq 'librados[.]so|API for I/O \[[^]]*RADOS' \
            "$case_out/ldd.txt" "$case_out/rpm-requires.txt" "$case_out/help.log"; then
        printf '%s: unexpectedly contains the RADOS backend\n' "$variant" >&2
        exit 1
    fi
done
printf '%s\n' 'Checked all three RPM builds, package dependencies, installed binaries, and POSIX controls.'
