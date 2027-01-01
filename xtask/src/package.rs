//! The packages.
//!
//! Linux: Arch, Debian and Fedora, each built in a container of its distribution, installed
//! there and started once.  Windows and macOS are built on their own system (native.rs).  The
//! GitHub workflow runs the same code.

use crate::{Result, container_runtime, images, maki, native, output, read, root, sh, version};
use std::fs;
use std::path::Path;
use std::process::Command;

pub struct Distro {
    pub name: &'static str,
    image: &'static str,
    /// What the build needs, from /src.  Runs once into an image of its own that is used
    /// again until the dependencies in `deps` change or the images are renewed (images.rs).
    setup: &'static str,
    /// The file in /src that names the build dependencies.
    deps: &'static str,
    /// Runs in the container with $VER; /src is the checkout, /out is dist/ with the source archive.
    script: &'static str,
    /// Then: what was built works
    smoke: &'static str,
}

pub const DISTROS: [Distro; 3] = [
    Distro {
        name: "arch",
        image: "docker.io/library/archlinux:latest",
        setup: r#"
            pacman -Syu --noconfirm --needed base-devel sccache >/dev/null
            # zstd -20 took a minute for maki alone; -9 is a few seconds and hardly bigger
            sed -i 's/^COMPRESSZST=.*/COMPRESSZST=(zstd -c -T0 -9 -)/' /etc/makepkg.conf
            bash -c '. /src/packaging/arch/PKGBUILD && pacman -S --noconfirm --needed "${depends[@]}" "${makedepends[@]}"' >/dev/null
            rm -rf /var/cache/pacman/pkg/*"#,
        deps: "packaging/arch/PKGBUILD",
        script: r#"
            useradd -m b
            echo "b ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/b
            mkdir /home/b/pkg
            cp /src/packaging/arch/PKGBUILD /out/nominal-$VER.tar.gz /home/b/pkg/
            sed -i "s/^pkgver=.*/pkgver=$VER/" /home/b/pkg/PKGBUILD
            chown -R b /home/b/pkg /cache
            su b -c "cd ~/pkg && makepkg -s --noconfirm"
            cp /home/b/pkg/nominal-$VER-*.pkg.tar.zst /out/nominal-linux-$(uname -m).pkg.tar.zst
            pacman -U --noconfirm /out/nominal-linux-$(uname -m).pkg.tar.zst >/dev/null"#,
        smoke: SMOKE,
    },
    Distro {
        name: "debian",
        image: "docker.io/library/debian:13",
        setup: r#"
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -qq
            apt-get install -y -qq build-essential rustup sccache >/dev/null
            mkdir /tmp/deps && cp -r /src/packaging/debian /tmp/deps/debian
            printf 'nominal (0-1) unstable; urgency=medium\n\n  * deps\n\n -- n <n@n>  Thu, 01 Jan 2026 00:00:00 +0000\n' > /tmp/deps/debian/changelog
            apt-get build-dep -y -qq /tmp/deps >/dev/null
            rm -r /tmp/deps
            rustup default stable >/dev/null 2>&1
            apt-get clean"#,
        deps: "packaging/debian/control",
        script: r#"
            export DEBIAN_FRONTEND=noninteractive
            mkdir /b && cd /b && tar xf /out/nominal-$VER.tar.gz && cd nominal-$VER
            cp -r packaging/debian debian
            cargo xtask debian-changelog > debian/changelog
            # libc6 diverts the loader for the move to /usr, and dpkg-shlibdeps then warns that it may be wrong. In here
            # nothing else is installed any more, so the diversion only confuses it
            dpkg-divert --package libc6 --no-rename --remove /lib64/ld-linux-x86-64.so.2 >/dev/null 2>&1 || true
            dpkg-buildpackage -us -uc -b
            cp ../nominal_$VER-*.deb /out/nominal-linux-$(uname -m).deb
            # the same programs without a package, for every Linux with a glibc this new
            mkdir -p /tmp/p/nominal
            cp /cache/target/release/nominal /cache/target/release/nominal-setup \
               /cache/target/release/nominal-remote /cache/target/release/maki \
               LICENSE THIRD_PARTY.md INSTALL.md /tmp/p/nominal/
            tar -C /tmp/p -czf /out/nominal-linux-$(uname -m).tar.gz nominal
            apt-get update -qq
            apt-get install -y -qq --no-install-recommends /out/nominal-linux-$(uname -m).deb >/dev/null"#,
        smoke: SMOKE,
    },
    Distro {
        name: "fedora",
        image: "registry.fedoraproject.org/fedora:45",
        setup: r#"
            dnf -y -q install rpm-build sccache 'dnf-command(builddep)' >/dev/null
            dnf -y -q builddep -D 'ver 0' /src/packaging/fedora/nominal.spec >/dev/null
            dnf -q clean all >/dev/null"#,
        deps: "packaging/fedora/nominal.spec",
        script: r#"
            rpmbuild -bb -D "ver $VER" -D "_sourcedir /out" -D "_rpmdir /rpms" /src/packaging/fedora/nominal.spec
            cp /rpms/*/nominal-$VER-*.rpm /out/nominal-linux-$(uname -m).rpm
            dnf -y -q --setopt=install_weak_deps=False install /out/nominal-linux-$(uname -m).rpm >/dev/null"#,
        smoke: SMOKE,
    },
];

/// The Windows installer from Linux: MinGW in a Fedora container (native.rs cross_to_windows).
/// The checkout is copied to /cache/tree, by content, so that cargo builds again only what changed.
pub const WINDOWS: Distro = Distro {
    name: "windows",
    image: "registry.fedoraproject.org/fedora:45",
    setup: r#"
        dnf -y -q install cargo rust rust-std-static-x86_64-pc-windows-gnu mingw64-gcc mingw64-gcc-c++ \
            mingw64-winpthreads-static cmake nasm git-core rsync zip sccache >/dev/null
        dnf -q clean all >/dev/null"#,
    deps: "Cargo.toml",
    script: r#"
        mkdir -p /cache/tree
        rsync -a --delete --exclude /target --exclude /dist --exclude /.git /src/ /cache/tree/
        cd /cache/tree
        cargo xtask package windows"#,
    // Only DLLs of Windows itself: nothing of MinGW that a Windows without it lacks
    smoke: r#"
        cd /cache/tree/target/package/windows/payload
        for f in *.exe /cache/tree/dist/nominal-install-windows-x86_64.exe; do
            dlls=$(x86_64-w64-mingw32-objdump -p "$f" | sed -n 's/^\s*DLL Name: //p' | tr 'A-Z' 'a-z' | sort -u)
            echo "$f: $(echo $dlls)"
            if echo "$dlls" | grep -qE 'libstdc|libgcc|libwinpthread|mingw'; then echo "$f needs a DLL of MinGW"; exit 1; fi
        done
        cp /cache/tree/dist/nominal-install-windows-x86_64.exe /cache/tree/dist/nominal-windows-x86_64.zip /out/"#,
};

/// After installing: maki starts, and the first start sets up a new user.
const SMOKE: &str = r#"
            cd /
            /usr/lib/nominal/maki --version
            nominal-remote --version
            export HOME="$(mktemp -d)"
            nominal mcp >/dev/null
            test "$(cut -d' ' -f1 "$HOME/.nominal/set-up")" = "$VER"
            test -f "$HOME/.config/maki/init.lua""#;

/// The fields of debian/changelog that dpkg needs; the notes are in CHANGELOG.md.
pub fn debian_changelog(version: &str) -> String {
    format!(
        "nominal ({version}-1) unstable; urgency=medium\n\n  * nominal {version}, see CHANGELOG.md\n\n -- nomfpv <nomfpv@users.noreply.github.com>  {}\n",
        output(Command::new("date").args(["-R", "-u"])).unwrap_or_else(|_| "Thu, 01 Jan 2026 00:00:00 +0000".into())
    )
}

struct Options {
    local: bool,
    git_ref: String,
    kinds: Vec<&'static str>,
}

fn parse(args: &[String]) -> Result<Options> {
    let mut o = Options { local: false, git_ref: "HEAD".into(), kinds: vec![] };
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--local" => o.local = true,
            "--ref" => o.git_ref = it.next().ok_or("--ref needs a value")?.clone(),
            "windows" => o.kinds.push("windows"),
            "macos" => o.kinds.push("macos"),
            name => {
                let d = DISTROS.iter().find(|d| d.name == name);
                o.kinds.push(d.ok_or_else(|| format!("unknown kind {name:?} (arch, debian, fedora, windows, macos)"))?.name);
            }
        }
    }
    if o.local && !o.kinds.is_empty() {
        return Err("--local builds for the running system and takes no kind".into());
    }
    if o.kinds.is_empty() && !o.local {
        o.kinds = if cfg!(windows) {
            vec!["windows"]
        } else if cfg!(target_os = "macos") {
            vec!["macos"]
        } else {
            DISTROS.iter().map(|d| d.name).chain(["windows"]).collect()
        };
    }
    Ok(o)
}

pub fn run(args: &[String]) -> Result {
    let o = parse(args)?;
    let root = root();
    let ver = version::check(None)?;
    let dist = root.join("dist");
    fs::create_dir_all(&dist).map_err(|e| e.to_string())?;
    // Windows itself, or Linux inside the container of the Windows build
    let in_container = std::env::var_os("NOMINAL_IN_CONTAINER").is_some();
    if cfg!(windows) && (o.local || o.kinds == ["windows"]) || in_container && o.kinds == ["windows"] {
        native::windows(&root, &dist)?;
    } else if o.kinds == ["macos"] {
        native::macos(&root, &dist, &ver)?;
    } else if o.kinds.contains(&"macos") || cfg!(windows) {
        return Err("Windows and macOS packages are built on their own system, one at a time".into());
    } else {
        if cfg!(not(unix)) {
            return Err("the Linux packages are built on Linux".into());
        }
        let git = |args: &[&str]| output(Command::new("git").args(args).current_dir(&root));
        let sha = git(&["rev-parse", "--verify", &format!("{}^{{commit}}", o.git_ref)])?;
        println!("== {} ({sha})", o.git_ref);
        source_archive(&root, &dist, &ver, &sha)?;
        if o.local {
            local(&root, &dist, &ver)?;
        } else {
            images::remind()?;
            let rt = container_runtime()?;
            for name in &o.kinds {
                let d = DISTROS.iter().chain([&WINDOWS]).find(|d| d.name == *name).ok_or("no such kind")?;
                println!("== {}", d.name);
                container(rt, d, &root, &dist, &ver)?;
            }
        }
    }
    println!("== done:");
    let mut files: Vec<_> = fs::read_dir(&dist).map_err(|e| e.to_string())?.flatten().map(|e| e.path()).collect();
    files.sort();
    for f in files {
        println!("{}", f.display());
    }
    Ok(())
}

/// nominal-VER.tar.gz: the commit, with maki and its patches in vendor/maki.
fn source_archive(root: &Path, dist: &Path, ver: &str, sha: &str) -> Result {
    let work = root.join("target/package/source");
    let _ = fs::remove_dir_all(&work);
    let top = work.join(format!("nominal-{ver}"));
    fs::create_dir_all(top.join("vendor/maki")).map_err(|e| e.to_string())?;
    let tar = work.join("part.tar");
    sh(Command::new("git").arg("-C").arg(root).args(["archive", "-o"]).arg(&tar).arg(sha))?;
    sh(Command::new("tar").arg("xf").arg(&tar).arg("-C").arg(&top))?;
    // the patches of that commit, not those in the working tree
    let maki = maki::source_with(&root.join("target/maki-src"), &top.join("patches"))?;
    maki::sync(&maki, &top.join("vendor/maki"))?;
    let _ = fs::remove_dir_all(top.join("target"));
    let out = dist.join(format!("nominal-{ver}.tar.gz"));
    sh(Command::new("tar").arg("czf").arg(out).arg("-C").arg(&work).arg(format!("nominal-{ver}")))
}

fn container(rt: &str, d: &Distro, root: &Path, dist: &Path, ver: &str) -> Result {
    // Docker runs as root, so hand the results back to the calling user.
    // Rootless podman already maps root in the container to that user.
    let owner = if rt == "docker" {
        format!("{}:{}", output(Command::new("id").arg("-u"))?, output(Command::new("id").arg("-g"))?)
    } else {
        "0:0".into()
    };
    // Compiler results and downloaded crates survive in a volume per distribution, or in
    // the directory NOMINAL_CACHE names (the GitHub workflow saves that one).
    let cache = match std::env::var("NOMINAL_CACHE") {
        Ok(dir) => {
            let dir = std::path::absolute(dir).map_err(|e| e.to_string())?;
            fs::create_dir_all(&dir).map_err(|e| format!("{}: {e}", dir.display()))?;
            dir.display().to_string()
        }
        Err(_) => format!("nominal-cache-{}", d.name),
    };
    let run = |name: Option<&str>| {
        let mut c = Command::new(rt);
        // label=disable: SELinux hosts would block the mounts; no effect elsewhere
        c.args(["run", "--security-opt", "label=disable"]);
        match name {
            Some(n) => c.args(["--name", n]),
            None => c.arg("--rm"),
        };
        c.args(["-e", &format!("VER={ver}"), "-v", &format!("{cache}:/cache")])
            .args(["-e", "SCCACHE_DIR=/cache/sccache", "-e", "SCCACHE_CACHE_SIZE=4G", "-e", "NOMINAL_IN_CONTAINER=1"])
            .args(["-e", "CARGO_HOME=/cache/cargo", "-e", "RUSTUP_HOME=/opt/rustup"])
            // kept from build to build: only what changed is compiled again
            .args(["-e", "CARGO_TARGET_DIR=/cache/target"])
            // the same source path every time, whatever the version (install.rs fixed_tree)
            .args(["-e", "NOMINAL_BUILD_ROOT=/cache/tree"])
            .args(["-v", &format!("{}:/out", dist.display()), "-v", &format!("{}:/src:ro", root.display())]);
        c
    };
    let image = prepared(rt, d, root, || run(Some(&format!("nominal-setup-{}", d.name))))?;
    sh(run(None).args([&image, "sh", "-euc", &format!("{}{}\nchown -R {owner} /out /cache", d.script, d.smoke)]))
        .map_err(|e| format!("{}: {e}", d.name))
}

/// The distribution's image with the build dependencies installed, made the first time
/// and again when they change or are renewed; older ones are removed.  With NOMINAL_IMAGES
/// (ghcr.io/OWNER, the GitHub workflow sets it) the images are kept there: the same compiler
/// every time is what makes the build cache fit.
fn prepared(rt: &str, d: &Distro, root: &Path, run: impl Fn() -> Command) -> Result<String> {
    use std::hash::{Hash, Hasher};
    let mut h = std::hash::DefaultHasher::new();
    (d.image, d.setup, dependencies(&read(&root.join(d.deps))?), images::date()?).hash(&mut h);
    let repo = format!("localhost/nominal-build-{}", d.name);
    let tag = format!("{repo}:{:016x}", h.finish());
    let kept = std::env::var("NOMINAL_IMAGES")
        .ok()
        .filter(|r| !r.is_empty())
        .map(|r| format!("{}/nominal-build-{}:{:016x}", r.to_lowercase(), d.name, h.finish()));
    let quiet = |c: &mut Command| c.stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null()).status();
    if quiet(Command::new(rt).args(["image", "inspect", &tag])).is_ok_and(|s| s.success()) {
        return Ok(tag);
    }
    if let Some(kept) = &kept
        && quiet(Command::new(rt).args(["pull", "-q", kept])).is_ok_and(|s| s.success())
    {
        println!("== {}: build dependencies from {kept}", d.name);
        sh(Command::new(rt).args(["tag", kept, &tag]))?;
        return Ok(tag);
    }
    println!("== {}: build dependencies into {tag}", d.name);
    let name = format!("nominal-setup-{}", d.name);
    let _ = quiet(Command::new(rt).args(["rm", "-f", &name]));
    let made = sh(run().args([d.image, "sh", "-euc", d.setup]))
        .and_then(|()| sh(Command::new(rt).args(["commit", "-q", &name, &tag]).stdout(std::process::Stdio::null())));
    let _ = quiet(Command::new(rt).args(["rm", "-f", &name]));
    made.map_err(|e| format!("{}: setting up the build dependencies: {e}", d.name))?;
    if let Some(kept) = &kept {
        sh(Command::new(rt).args(["tag", &tag, kept]))?;
        // the build goes on without it, only the next one has to make the image again
        if let Err(e) = sh(Command::new(rt).args(["push", "-q", kept])) {
            images::warn(&format!("{kept} could not be stored: {e}"));
        }
    }
    let all = output(Command::new(rt).args(["images", "--format", "{{.Repository}}:{{.Tag}}", &repo]))?;
    for old in all.lines().filter(|t| *t != tag && t.starts_with(&repo)) {
        let _ = quiet(Command::new(rt).args(["rmi", old]));
    }
    Ok(tag)
}

/// The lines of a package file that name what the build needs.  The rest, such as the version,
/// changes with every release and must not make a new image.
fn dependencies(file: &str) -> Vec<&str> {
    let mut inside = false;
    let named = |l: &str| ["BuildRequires:", "Build-Depends:", "depends=(", "makedepends=("].iter().any(|k| l.starts_with(k));
    file.lines()
        .filter(|l| {
            inside = named(l) || inside && l.starts_with([' ', '\t']);
            inside
        })
        .collect()
}

/// Build the running system's own package format; no container and no test installation.
fn local(root: &Path, dist: &Path, ver: &str) -> Result {
    let os = read(Path::new("/etc/os-release"))?;
    let family = family(&os).ok_or(
        "--local works on Fedora, Debian, Arch and systems based on them; \
         without --local the packages are built in containers",
    )?;
    println!("== {family} (local)");
    // The build tree and cargo's results stay in target/package/cache: the next build is quick
    let cache = root.join("target/package/cache");
    // SAFETY: before any thread is started
    unsafe {
        std::env::set_var("NOMINAL_BUILD_ROOT", cache.join("tree"));
        std::env::set_var("CARGO_TARGET_DIR", cache.join("target"));
    }
    let work = root.join("target/package").join(family);
    let _ = fs::remove_dir_all(&work);
    fs::create_dir_all(&work).map_err(|e| format!("{}: {e}", work.display()))?;
    match family {
        "fedora" => local_rpm(root, dist, &work, ver),
        "debian" => local_deb(dist, &work, ver),
        _ => local_arch(root, dist, &work, ver),
    }
}

/// Package family from os-release: the distribution itself, else what it is based on.
fn family(os_release: &str) -> Option<&'static str> {
    let value = |key: &str| {
        let line = os_release.lines().find_map(|l| l.strip_prefix(key)?.strip_prefix('='));
        line.unwrap_or("").trim_matches(['"', '\'']).to_string()
    };
    let ids = format!("{} {}", value("ID"), value("ID_LIKE"));
    ids.split_whitespace().find_map(|id| DISTROS.iter().map(|d| d.name).find(|name| *name == id))
}

fn local_rpm(root: &Path, dist: &Path, work: &Path, ver: &str) -> Result {
    let spec = root.join("packaging/fedora/nominal.spec");
    let define = |k: &str, v: &Path| format!("{k} {}", v.display());
    sh(Command::new("rpmbuild")
        .arg("-bb")
        .args(["-D", &format!("ver {ver}")])
        .args(["-D", &define("_topdir", work), "-D", &define("_sourcedir", dist), "-D", &define("_rpmdir", dist)])
        .args(["-D", "_build_name_fmt %%{NAME}-linux-%%{ARCH}.rpm"])
        .arg(&spec))
    .map_err(|e| format!("{e}\nmissing build dependencies?  sudo dnf builddep -D 'ver 0' {}", spec.display()))
}

fn local_deb(dist: &Path, work: &Path, ver: &str) -> Result {
    sh(Command::new("tar").arg("xf").arg(dist.join(format!("nominal-{ver}.tar.gz"))).arg("-C").arg(work))?;
    let src = work.join(format!("nominal-{ver}"));
    sh(Command::new("cp").arg("-r").arg(src.join("packaging/debian")).arg(src.join("debian")))?;
    fs::write(src.join("debian/changelog"), debian_changelog(ver)).map_err(|e| e.to_string())?;
    sh(Command::new("dpkg-buildpackage").args(["-us", "-uc", "-b"]).current_dir(&src))
        .map_err(|e| format!("{e}\nmissing build dependencies?  sudo apt install dpkg-dev && sudo apt build-dep {}", src.display()))?;
    for f in fs::read_dir(work).map_err(|e| e.to_string())?.flatten().map(|e| e.path()) {
        if f.extension().is_some_and(|x| x == "deb") {
            fs::copy(&f, dist.join(format!("nominal-linux-{}.deb", std::env::consts::ARCH))).map_err(|e| e.to_string())?;
        }
    }
    Ok(())
}

fn local_arch(root: &Path, dist: &Path, work: &Path, ver: &str) -> Result {
    let tarball = format!("nominal-{ver}.tar.gz");
    let pkgbuild = read(&root.join("packaging/arch/PKGBUILD"))?;
    let pkgbuild: Vec<String> =
        pkgbuild.lines().map(|l| if l.starts_with("pkgver=") { format!("pkgver={ver}") } else { l.to_string() }).collect();
    fs::write(work.join("PKGBUILD"), pkgbuild.join("\n") + "\n").map_err(|e| e.to_string())?;
    fs::copy(dist.join(&tarball), work.join(&tarball)).map_err(|e| format!("{tarball}: {e}"))?;
    sh(Command::new("makepkg").args(["-sf"]).env("PKGDEST", work).current_dir(work))?;
    // the same name in every release, as the other files
    for f in fs::read_dir(work).map_err(|e| e.to_string())?.flatten().map(|e| e.path()) {
        if f.to_string_lossy().ends_with(".pkg.tar.zst") {
            fs::copy(&f, dist.join(format!("nominal-linux-{}.pkg.tar.zst", std::env::consts::ARCH))).map_err(|e| e.to_string())?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(s: &str) -> Vec<String> {
        s.split_whitespace().map(String::from).collect()
    }

    #[test]
    fn families() {
        assert_eq!(family("NAME=Fedora\nID=fedora\n"), Some("fedora"));
        assert_eq!(family("ID=nobara\nID_LIKE=\"rhel centos fedora\"\n"), Some("fedora"));
        assert_eq!(family("ID=linuxmint\nID_LIKE=\"ubuntu debian\"\n"), Some("debian"));
        assert_eq!(family("ID=cachyos\nID_LIKE=arch\n"), Some("arch"));
        assert_eq!(family("ID=\"opensuse-tumbleweed\"\nID_LIKE=\"opensuse suse\"\n"), None);
    }

    #[test]
    fn only_dependencies_make_a_new_image() {
        let spec = "Version: 1\nBuildRequires:  cmake\nRequires: x\n%changelog\n- y\n";
        assert_eq!(dependencies(spec), ["BuildRequires:  cmake"]);
        let control = "Source: n\nBuild-Depends: a,\n               b\nHomepage: h\n\nDepends: c\n";
        assert_eq!(dependencies(control), ["Build-Depends: a,", "               b"]);
        for d in &DISTROS {
            let file = read(&root().join(d.deps)).unwrap();
            let found = dependencies(&file);
            assert!(found.iter().any(|l| l.contains("cmake")), "{}: {found:?}", d.name);
        }
    }

    #[test]
    fn options() {
        let o = parse(&[]).unwrap();
        assert_eq!((o.local, o.git_ref.as_str()), (false, "HEAD"));
        let o = parse(&args("--ref v2.2.0 fedora")).unwrap();
        assert_eq!((o.git_ref.as_str(), o.kinds.as_slice()), ("v2.2.0", &["fedora"][..]));
        assert!(parse(&args("--local")).unwrap().local);
        assert!(parse(&args("--local arch")).is_err());
        assert!(parse(&args("suse")).is_err());
        assert!(parse(&args("--ref")).is_err());
        assert_eq!(parse(&args("windows")).unwrap().kinds, ["windows"]);
    }
}
