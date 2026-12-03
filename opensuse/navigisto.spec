#
# navigisto -- an Emacs-like browser whose engine is a choice, not a fact
#
# SPDX-License-Identifier: MIT
# Copyright © Josep Bigorra <jjbigorra@gmail.com>
#
# The openSUSE recipe, which builds the Rust host and installs the Scheme
# tree, because the browser is Guile and the host is the only part a
# compiler is needed for.

Name:           navigisto
Version:        0.4.0
Release:        0
Summary:        An Emacs-like browser whose engine is a choice, not a fact
License:        MIT
URL:            https://github.com/jjbigorra/navigisto
Source:         %{name}-%{version}.tar.gz
BuildRequires:  guile
BuildRequires:  cargo
BuildRequires:  rust
BuildRequires:  rust-std
BuildRequires:  pkgconfig(gtk4)
BuildRequires:  pkgconfig(pango)
BuildRequires:  pkgconfig(cairo)
Requires:       guile
Requires:       gtk4

%description
A browser in GNU Guile that is Emacs-like in its buffers, windows,
keymaps, modes and minibuffer, and backend agnostic in its engines:
Chrome, Gecko, Ladybird and WebKit are drivers of one page-reading
browser rather than four browsers.

%prep
%setup -q

%build
cargo build --release -p navigisto-host

%check
./scripts/test.sh

%install
%{__install} -D -m 0755 bin/navigisto %{buildroot}%{_bindir}/navigisto
%{__install} -D -m 0755 target/release/navigisto-host %{buildroot}%{_libexecdir}/navigisto/navigisto-host
cp -r scheme %{buildroot}%{_datadir}/navigisto/scheme
%{__install} -D -m 0644 doc/navigisto.1 %{buildroot}%{_mandir}/man1/navigisto.1
%{__install} -D -m 0644 navigisto.desktop %{buildroot}%{_datadir}/applications/navigisto.desktop
%{__install} -D -m 0644 navigisto.metainfo.xml %{buildroot}%{_datadir}/metainfo/navigisto.metainfo.xml

%files
%{_bindir}/navigisto
%{_libexecdir}/navigisto/navigisto-host
%{_datadir}/navigisto
%{_mandir}/man1/navigisto.1%{?ext_man}
%{_datadir}/applications/navigisto.desktop
%{_datadir}/metainfo/navigisto.metainfo.xml

%changelog
