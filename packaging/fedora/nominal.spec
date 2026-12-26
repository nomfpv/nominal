# cargo builds the programs stripped; there is no debug info to split off
%global debug_package %{nil}
# The changelog is CHANGELOG.md: the time of the build comes from cargo xtask, not from %changelog
%global source_date_epoch_from_changelog 0
# zstd level 19 took a minute for maki alone; 9 is a few seconds and hardly bigger
%global _binary_payload w9T.zstdio
# The version comes from Cargo.toml: cargo xtask package passes it as -D "ver X.Y.Z"
%{!?ver: %global ver 0}

Name:           nominal
Version:        %{ver}
Release:        1%{?dist}
Summary:        AI coding agent in the terminal
License:        LicenseRef-nominal-1.0 AND MIT
URL:            https://github.com/nomfpv/nominal
Source0:        %{url}/releases/download/v%{version}/%{name}-%{version}.tar.gz
ExclusiveArch:  x86_64 aarch64

BuildRequires:  cargo >= 1.92
BuildRequires:  rust >= 1.92
BuildRequires:  gcc-c++
BuildRequires:  cmake
BuildRequires:  git-core
BuildRequires:  pkgconf
Requires:       git-core
Requires:       curl
Recommends:     konsole
Recommends:     libnotify
Recommends:     libglvnd-egl
Recommends:     libxkbcommon

%description
nominal starts miku, its own build of the coding agent maki, with DeepSeek,
Mistral, GLM, Gemini and Claude, and keeps the keys, settings and plugins.
Each user is set up at the first start: settings, the Konsole profile and the
app launcher.

%prep
%autosetup

%build
# everything is built by the install step

%install
# Fedora's flags mean one thread per crate and full debug info, which nobody would see
unset RUSTFLAGS
cargo xtask install --destdir %{buildroot}

%check
%{buildroot}/usr/lib/nominal/maki --version

%files
%license LICENSE
/usr/bin/*
/usr/lib/nominal
/usr/share/applications/nominal.desktop
/usr/share/icons/hicolor/256x256/apps/nominal.png
/usr/share/konsole/Nominal.colorscheme
/usr/share/konsole/Nominal.profile
%doc /usr/share/doc/nominal
