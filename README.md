# wcc-installer — rootless WCC installer

One command builds the [Witchcraft Compiler Collection (WCC)](https://github.com/endrazine/wcc)
and its `wsh` shell on a Linux host **without root**, by fetching build
dependencies into a private sysroot. Written for the
[GCC Compile Farm](https://portal.cfarm.net/), where you get an unprivileged
shell on many architectures and cannot `apt install` anything.

## Quick start

```sh
bash -c "$(curl -fsSL https://raw.githubusercontent.com/endrazine/wcc-installer/v1/install-wcc.sh)"
```

The example pins tag `v1`, so you run exactly the reviewed version. A rolling
form (`.../main/install-wcc.sh`) also works but can change between runs.

Prefer to read before running — always a good idea for `curl | sh`:

```sh
curl -fsSLO https://raw.githubusercontent.com/endrazine/wcc-installer/v1/install-wcc.sh
less install-wcc.sh && sh install-wcc.sh
```

## Options (environment variables)

| Variable   | Default        | Meaning                                         |
|------------|----------------|-------------------------------------------------|
| `WCC_REF`  | `master`       | WCC commit or tag to build (pin it for results) |
| `ROOT`     | `~/wcc-env`    | install prefix (wiped and rebuilt on each run)  |
| `JOBS`     | `nproc`        | parallel `make` jobs                            |
| `WCC_REPO` | upstream WCC   | source repository URL                           |

Example:

```sh
WCC_REF=sal-multiarch-v1 ROOT=/scratch/wcc \
  bash -c "$(curl -fsSL https://raw.githubusercontent.com/endrazine/wcc-installer/v1/install-wcc.sh)"
```

## What it does

1. Checks the toolchain (`gcc`, `make`, `git`, `dpkg`, `apt`). These need root
   to install; on cfarm they are already present.
2. Fetches build dependencies into `$ROOT/sysroot` with `apt-get download` +
   `dpkg-deb -x` — no root. Resolves Debian/Ubuntu package-name differences
   (e.g. `libbfd-dev`/`libsframe-dev` fold into `binutils-dev` on Debian) and
   repoints dangling `-dev` symlinks at the system runtime libraries.
3. Builds WCC at `WCC_REF` against the sysroot, baking an **absolute rpath** so
   `wsh` finds its libraries at runtime with no `LD_PRELOAD`/`LD_LIBRARY_PATH`.
4. Stages the `wsh` scripts and writes a `wsh` wrapper (sets `-S` and the
   rpath). Symlinks it into `~/.local/bin` or `~/bin` if either exists.
5. Writes `$ROOT/manifest.txt` — arch, endianness, kernel, page size, gcc,
   libc, and the exact commit — the provenance record for a benchmark run.

Run WCC with the wrapper, never the raw `bin/wsh` (which has no `-S` default):

```sh
~/wcc-env/wsh /lib/$(gcc -print-multiarch)/libc.so.6
```

## Supported platforms

Debian/Ubuntu (apt) rootless, any architecture. RPM-based hosts
(`dnf download` + `rpm2cpio | cpio`) are not handled yet — contributions
welcome. Requires a system toolchain and `cargo` (for the Rust demangler;
`rustup` installs into `$HOME` without root if it is missing).

## Security

`curl | sh` executes code you have not read. Pin to a tag, or download and read
the script first. The script wraps its whole body in a brace group, so a
truncated download fails to parse and runs nothing rather than executing a
partial command.

## Related

- WCC: https://github.com/endrazine/wcc
- SAL multi-architecture benchmarks:
  `wcc-sal-benchmark-riscv64`, `-aarch64`, `-mips`, `-s390x`

## License

MIT.
