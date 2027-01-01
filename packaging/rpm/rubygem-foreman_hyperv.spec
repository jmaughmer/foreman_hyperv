%global gem_name foreman_hyperv
%global gem_version 0.3.0

Name:           rubygem-foreman_hyperv
Version:        %{gem_version}
Release:        1%{?dist}
Summary:        Hyper-V compute resource plugin for Foreman
License:        GPL-3.0-only
URL:            https://github.com/ananace/foreman_hyperv
Source0:        %{url}/archive/refs/tags/v%{gem_version}.tar.gz
BuildArch:      noarch

# EL9 packaging for Foreman 3.14-5.0 / Katello 4.21.
Requires:       foreman >= 3.14
Requires:       rubygem(fog-hyperv) >= 0.3
Requires:       rubygem(fog-hyperv) < 0.4
Requires:       rubygem(foreman_bootdisk) >= 22.0
Requires:       rubygem(foreman-tasks) >= 11.0
BuildRequires:  ruby
BuildRequires:  rubygems

%description
Foreman Hyper-V compute resource plugin, packaged for EL9.

%prep
%autosetup -n foreman_hyperv-%{gem_version}

%build
gem build foreman_hyperv.gemspec

%install
rm -rf %{buildroot}
mkdir -p %{buildroot}%{gem_dir}
gem install --local --ignore-dependencies --no-document \
  --install-dir %{buildroot}%{gem_dir} \
  %{gem_name}-%{gem_version}.gem

# Keep the installed tree readable with a hardened build umask.
find %{buildroot}%{gem_dir} -type d -exec chmod 0755 {} +
find %{buildroot}%{gem_dir} -type f -exec chmod 0644 {} +

install -d -m 0755 %{buildroot}/usr/share/foreman/bundler.d
printf '%s\n' "gem 'foreman_hyperv'" \
  > %{buildroot}/usr/share/foreman/bundler.d/foreman_hyperv.rb
chmod 0644 %{buildroot}/usr/share/foreman/bundler.d/foreman_hyperv.rb

%post
cat >&2 <<'EOF'
foreman_hyperv: restart Foreman after installing or upgrading:
  foreman-maintain service restart
EOF

%files
%defattr(-, root, root, -)
%{gem_dir}/cache/foreman_hyperv-*.gem
%{gem_dir}/gems/foreman_hyperv-%{version}/
%{gem_dir}/specifications/foreman_hyperv-%{version}.gemspec
/usr/share/foreman/bundler.d/foreman_hyperv.rb
%license %{gem_dir}/gems/foreman_hyperv-%{version}/LICENSE.txt
%doc %{gem_dir}/gems/foreman_hyperv-%{version}/README.md

%changelog
* Wed Dec 30 2026 Foreman Hyper-V maintainers - 0.3.0-1
- Add EL9 RPM packaging for foreman_hyperv 0.3.0.
