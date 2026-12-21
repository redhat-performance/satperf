#!/usr/bin/env python3
"""Build a patched container image from GitHub PRs, local diffs and/or RPMs.

Generates a Containerfile that layers RPMs and PR diffs onto an RPM-based
product image (e.g. quay.io/foreman/foreman:nightly), builds it with podman,
and prints the resulting tag. The base image's own USER is restored at the end.

Usage (RPMs: URL, NVR or local path, installed in a single dnf transaction):
    ./build_patched_container_image.py \\
        --base quay.io/foreman/candlepin:foreman-nightly \\
        --rpm https://rpms.example.com/tomcat-10.1.49-6.el10.noarch.rpm \\
        --tag localhost/candlepin:patched

Usage (apply_prs format — same as the Ansible role):
    ./build_patched_foreman.py --apply-prs '{
        targets: [
            {org: theforeman, repo: foreman,
             base_dir: /usr/share/foreman, prs: [10942, 10955]},
            {org: Katello, repo: katello,
             base_dir: "/usr/share/gems/gems/katello-*",
             prs: [11701]}
        ]
    }'

Usage (simple format):
    ./build_patched_foreman.py \\
        --pr theforeman/foreman:10942 \\
        --pr Katello/katello:11701 \\
        --tag localhost/foreman:pr-test

Usage (GitHub PR URLs also work):
    ./build_patched_foreman.py \\
        --pr https://github.com/theforeman/foreman/pull/10942 \\
        --pr https://github.com/Katello/katello/pull/11701

Usage (local diffs):
    ./build_patched_foreman.py \\
        --diff theforeman/foreman:/tmp/foreman.diff \\
        --diff Katello/katello:/tmp/katello.diff \\
        --tag localhost/foreman:local-test

Gem dependencies are auto-detected from gemspec changes in PR diffs.

Integration with foremanctl:
    After building, override the foreman image in images.yml:
        foreman_container_image: "localhost/foreman"
        foreman_container_tag: "pr-test"
    Then run: foremanctl deploy
"""

import argparse
import json
import logging
import os
import re
import shutil
import subprocess
import sys
import tempfile

log = logging.getLogger(__name__)

DEFAULT_EXCLUDES = ['*/test/*', '*/spec/*']
DEFAULT_FORGE = 'https://github.com'
DEFAULT_RAW = 'https://raw.githubusercontent.com'


def parse_pr(spec):
    """Parse a PR reference into (org, repo, number).

    Supported formats:
      - org/repo:number
      - https://github.com/org/repo/pull/number
    """
    url_match = re.match(r'^https?://github\.com/([^/]+)/([^/]+)/pull/(\d+)/?$', spec)
    if url_match:
        org, repo, number = url_match.groups()
        return org, repo, int(number)
    try:
        repo_part, number = spec.rsplit(':', 1)
        org, repo = repo_part.split('/', 1)
        return org, repo, int(number)
    except (ValueError, AttributeError):
        raise argparse.ArgumentTypeError(
            f"Invalid PR format: '{spec}'. Expected org/repo:number "
            f"(e.g. theforeman/foreman:10942)"
        )


def parse_diff(spec):
    """Parse 'org/repo:/path/to.diff' into (org, repo, path)."""
    try:
        repo_part, diff_path = spec.split(':', 1)
        org, repo = repo_part.split('/', 1)
    except (ValueError, AttributeError):
        raise argparse.ArgumentTypeError(
            f"Invalid diff format: '{spec}'. Expected org/repo:/path/to.diff "
            f"(e.g. theforeman/foreman:/tmp/foreman.diff)"
        )

    if not diff_path:
        raise argparse.ArgumentTypeError(f"Missing diff path in '{spec}'")
    if not os.path.isfile(diff_path):
        raise argparse.ArgumentTypeError(f"Diff file not found: '{diff_path}'")

    return org, repo, diff_path


def parse_apply_prs(spec_string):
    """Parse apply_prs JSON/YAML string into a list of target dicts."""
    try:
        import yaml
        data = yaml.safe_load(spec_string)
    except ImportError:
        data = json.loads(spec_string)

    if not isinstance(data, dict) or 'targets' not in data:
        raise argparse.ArgumentTypeError(
            "apply_prs spec must have a 'targets' key"
        )
    for t in data['targets']:
        for key in ('org', 'repo', 'base_dir', 'prs'):
            if key not in t:
                raise argparse.ArgumentTypeError(
                    f"Target missing required key '{key}': {t}"
                )
    return data


def fetch_diff(org, repo, pr_number, dest_dir, forge=DEFAULT_FORGE):
    """Download a PR diff from GitHub/GitLab. Returns the local filename."""
    url = f'{forge}/{org}/{repo}/pull/{pr_number}.diff'
    filename = f'{org}-{repo}-{pr_number}.diff'
    dest = os.path.join(dest_dir, filename)
    log.info('Fetching %s/%s#%d → %s', org, repo, pr_number, filename)
    result = subprocess.run(
        ['curl', '-L', '-sf', '-o', dest, url],
        capture_output=True, text=True,
    )
    if result.returncode != 0:
        log.error('Failed to fetch %s (curl exit %d)', url, result.returncode)
        sys.exit(1)
    size = os.path.getsize(dest)
    if size == 0:
        log.error('Empty diff for %s/%s#%d — PR may not exist', org, repo, pr_number)
        sys.exit(1)
    log.info('  %d bytes', size)
    return filename


def fetch_pr_head(org, repo, pr_number):
    """Return (repo, ref) to fetch a PR's files from, durable against branch or fork deletion.

    refs/pull/N/head stays reachable on the base repo even after a merge/close
    deletes the fork's named head branch, and is served anonymously by
    raw.githubusercontent.com.
    """
    return f'{org}/{repo}', f'refs/pull/{pr_number}/head'


def parse_diff_changed_files(diff_path):
    """Return [{'filename':..., 'status':...}] for a PR diff.

    Mirrors the fields GitHub's pulls/N/files API returns, parsed from the
    diff itself so no API quota is consumed: 'added' for new files, 'removed'
    for deletions, 'renamed' for renames, 'modified' otherwise.
    """
    files = []
    current = None
    with open(diff_path, encoding='utf-8', errors='replace') as handle:
        for line in handle:
            match = re.match(r'^diff --git a/(.+?) b/(.+)$', line)
            if match:
                if current is not None:
                    files.append(current)
                current = {'filename': match.group(2), 'status': 'modified'}
                continue
            if current is None:
                continue
            if line.startswith('new file mode'):
                current['status'] = 'added'
            elif line.startswith('deleted file mode'):
                current['status'] = 'removed'
            elif line.startswith('rename from'):
                current['status'] = 'renamed'
    if current is not None:
        files.append(current)
    return files


def fetch_pr_changed_files(org, repo, pr_number, forge=DEFAULT_FORGE):
    """Return [{'filename':..., 'status':...}] for a PR, parsed from its diff."""
    with tempfile.TemporaryDirectory(prefix='pr-files-') as tmpdir:
        diff_file = fetch_diff(org, repo, pr_number, tmpdir, forge)
        return parse_diff_changed_files(os.path.join(tmpdir, diff_file))


def fetch_raw_file(head_repo, head_ref, filename, dest_path, forge_raw=DEFAULT_RAW):
    """Download a file's content at a ref (branch, tag, SHA, or refs/pull/N/head). Returns True if found."""
    url = f'{forge_raw}/{head_repo}/{head_ref}/{filename}'
    os.makedirs(os.path.dirname(dest_path), exist_ok=True)
    result = subprocess.run(
        ['curl', '-L', '-sf', '-o', dest_path, url],
        capture_output=True, text=True,
    )
    return result.returncode == 0


def copy_diff(org, repo, diff_path, dest_dir):
    """Copy a local diff file into the build dir. Returns the local filename."""
    filename = f'{org}-{repo}-{os.path.basename(diff_path)}'
    dest = os.path.join(dest_dir, filename)
    log.info('Copying local diff %s → %s', diff_path, filename)
    shutil.copy2(diff_path, dest)
    size = os.path.getsize(dest)
    if size == 0:
        log.error('Empty diff file: %s', diff_path)
        sys.exit(1)
    log.info('  %d bytes', size)
    return filename


def parse_gem_dependency(line):
    """Extract gem name and version from a gemspec add_dependency line.

    Examples:
        '  gem.add_dependency "faraday", ">= 2.0.0", "< 3.0.0"' -> ('faraday', '>= 2.0.0')
        '  gem.add_dependency "faraday-multipart", "~> 1.0"'     -> ('faraday-multipart', '~> 1.0')
        '  gem.add_dependency "rest-client"'                      -> ('rest-client', None)
    """
    import re
    m = re.search(r'add_dependency\s+["\']([^"\']+)["\'](?:\s*,\s*["\']([^"\']+)["\'])?', line)
    if not m:
        return None, None
    return m.group(1), m.group(2)


def parse_gemspec_changes(diff_path):
    """Scan a PR diff for gemspec dependency changes.

    Returns (gems_to_install, gems_to_remove, old_versions) where:
      gems_to_install: list of gem specs ('name:version') for gem_install_cmd()
      gems_to_remove: sorted list of gem names to remove
      old_versions: dict of {gem_name: old_version_constraint} for spec patching
    """
    to_install = []
    to_remove = set()
    old_versions = {}
    in_gemspec = False

    with open(diff_path) as f:
        for line in f:
            if line.startswith('diff --git') and '.gemspec' in line:
                in_gemspec = True
                continue
            if line.startswith('diff --git'):
                in_gemspec = False
                continue
            if not in_gemspec:
                continue
            if not (line.startswith('+') or line.startswith('-')):
                continue
            if line.startswith('+++') or line.startswith('---'):
                continue
            if 'add_dependency' not in line:
                continue

            name, version = parse_gem_dependency(line[1:])
            if not name:
                continue

            if line.startswith('-'):
                to_remove.add(name)
                if version:
                    old_versions[name] = version
            elif line.startswith('+'):
                spec = f'{name}:{version}' if version else name
                to_install.append(spec)

    install_names = {s.split(':')[0] for s in to_install}
    pure_removes = to_remove - install_names

    return to_install, sorted(pure_removes), old_versions


def patch_command(diff_file, base_dir, excludes):
    """Shell command to filterdiff + patch a diff file."""
    exclude_args = ' '.join(f"--exclude='{p}'" for p in excludes)
    return (
        f'cd {base_dir} && \\\n'
        f'    filterdiff {exclude_args} < /tmp/{diff_file} '
        f'| patch -p1 --forward --batch'
    )


def resolve_base_dir(base_dir):
    """Wrap glob-containing base_dir in shell expansion for Containerfile."""
    if '*' in base_dir or '?' in base_dir:
        return f'$(ls -d {base_dir} | head -1)'
    return base_dir


def gem_install_cmd(gem_spec):
    """Convert a gem spec like 'faraday~>2.0' or 'faraday:~>2.0' into gem install args."""
    for sep in [':', '~>']:
        if sep in gem_spec and sep != ':':
            name, version = gem_spec.split('~>', 1)
            name = name.rstrip(':').strip()
            return f"gem install --no-document {name} --version '~> {version.strip()}'"
        elif ':' in gem_spec:
            parts = gem_spec.split(':', 1)
            if len(parts) == 2 and parts[1].strip():
                return f"gem install --no-document {parts[0]} --version '{parts[1].strip()}'"
    return f'gem install --no-document {gem_spec}'


def is_url(spec):
    return spec.startswith(('http://', 'https://'))


def stage_rpms(rpm_specs, build_dir, download=True):
    """Put URL and file RPMs into the build context; pass NVRs through.

    URLs are downloaded on the host rather than inside the build: the host is
    where CA trust, proxies and credentials for internal mirrors are set up,
    and the product image usually lacks them.

    Returns (dnf_args, nvras): dnf_args are the specs as seen inside the build
    (NVRs unchanged, staged files under /tmp/rpms/); nvras are the
    name-version-release.arch of staged files, used to verify the result.
    """
    rpm_dir = os.path.join(build_dir, 'rpms')
    dnf_args = []
    nvras = []
    for spec in rpm_specs:
        if not (is_url(spec) or os.path.isfile(spec)):
            dnf_args.append(spec)
            continue
        name = os.path.basename(spec)
        os.makedirs(rpm_dir, exist_ok=True)
        if is_url(spec) and not download:
            log.info('Would download %s', spec)
        elif is_url(spec):
            log.info('Downloading %s', spec)
            result = subprocess.run(['curl', '-fsSL', '-o', os.path.join(rpm_dir, name), spec],
                                    capture_output=True, text=True)
            if result.returncode != 0:
                log.error('Failed to download %s: %s', spec, result.stderr.strip())
                sys.exit(1)
        else:
            shutil.copy2(spec, rpm_dir)
        dnf_args.append(f'/tmp/rpms/{name}')
        nvras.append(name.removesuffix('.rpm'))
    return dnf_args, nvras


def rpm_install_lines(dnf_args, has_local):
    # Staged URL/file RPMs may come from ad-hoc unsigned builds.
    nogpgcheck = any(a.startswith('/tmp/rpms/') for a in dnf_args)
    lines = ['', '# Install RPMs']
    if has_local:
        lines.append('COPY rpms/ /tmp/rpms/')
    specs = ' \\\n        '.join(dnf_args)
    lines.append(
        f'RUN dnf install -y --nodocs{" --nogpgcheck" if nogpgcheck else ""} \\\n'
        f'        {specs} && \\\n'
        f'    dnf clean all{" && rm -rf /tmp/rpms" if has_local else ""}'
    )
    return lines


def generate_containerfile(pr_groups, base_image, gems, gems_remove, spec_patches, spec_removes, rebuild_assets,
                           rpm_args=(), has_local_rpms=False, final_user='foreman',
                           entrypoint=None, cmd=None):
    """Generate a Containerfile that applies RPMs and PR diffs to the base image.

    pr_groups is a list of (org, repo, pr_number, diff_file, base_dir, excludes).
    spec_patches is a list of (base_dir, gem_name, old_version, new_version) for version updates.
    spec_removes is a list of (base_dir, gem_name) for dependency removals.
    """
    lines = [
        f'FROM {base_image}',
        'USER root',
    ]
    if pr_groups:
        lines += ['', 'RUN dnf install -y --nodocs patchutils && dnf clean all']

    if rpm_args:
        lines += rpm_install_lines(rpm_args, has_local_rpms)

    if gems_remove:
        lines.append('')
        lines.append('# Remove conflicting gems (rm for RPM-owned, uninstall for user-installed)')
        for gem_name in gems_remove:
            lines.append(
                f'RUN rm -rf /usr/share/gems/gems/{gem_name}-* '
                f'/usr/share/gems/specifications/{gem_name}-* || true'
            )

    if gems:
        lines.append('')
        lines.append('# Install gems')
        # Build tools needed for native extensions
        lines.append('RUN dnf install -y --nodocs gcc make ruby-devel redhat-rpm-config 2>/dev/null || true')
        for gem_spec in gems:
            lines.append(f'RUN {gem_install_cmd(gem_spec)}')
        lines.append('RUN dnf remove -y gcc make ruby-devel redhat-rpm-config 2>/dev/null && dnf clean all || true')

    for org, repo, pr_number, diff_file, base_dir, excludes in pr_groups:
        lines.append('')
        lines.append(f'# {org}/{repo}#{pr_number}')
        lines.append(f'COPY {diff_file} /tmp/')

        resolved = resolve_base_dir(base_dir)
        if resolved != base_dir:
            cmd = (
                f'PATCHDIR={resolved} && \\\n'
                f'    {patch_command(diff_file, "$PATCHDIR", excludes)}'
            )
        else:
            cmd = patch_command(diff_file, base_dir, excludes)

        lines.append(
            f'RUN {cmd} || \\\n'
            f'    echo "WARN: Patch {org}/{repo}#{pr_number} partially applied"'
        )

    if spec_patches or spec_removes:
        lines.append('')
        lines.append('# Update compiled gemspec specifications for bundler_ext')

        for base_dir, gem_name, old_version, new_version in spec_patches:
            spec_glob = base_dir.replace('/gems/gems/', '/gems/specifications/') + '.gemspec'
            spec_var = f'SPECFILE=$(ls {spec_glob} 2>/dev/null | head -1)'
            if old_version and new_version:
                lines.append(
                    f'RUN {spec_var} && \\\n'
                    f'    sed -i \'s|"{gem_name}", "{old_version}"|"{gem_name}", "{new_version}"|\' "$SPECFILE"'
                )
            elif new_version:
                lines.append(
                    f'RUN {spec_var} && \\\n'
                    f'    grep -q \'{gem_name}\' "$SPECFILE" || \\\n'
                    f'    sed -i \'/"faraday"/a\\  s.add_runtime_dependency(%q<{gem_name}>.freeze, ["{new_version}"])\' "$SPECFILE"'
                )

        for base_dir, gem_name in spec_removes:
            spec_glob = base_dir.replace('/gems/gems/', '/gems/specifications/') + '.gemspec'
            lines.append(
                f'RUN SPECFILE=$(ls {spec_glob} 2>/dev/null | head -1) && \\\n'
                f'    sed -i \'/{gem_name}/d\' "$SPECFILE" || true'
            )

    if rebuild_assets:
        lines.append('')
        lines.append('RUN cd /usr/share/foreman && \\')
        lines.append('    RAILS_ENV=production DATABASE_URL=nulldb://nohost \\')
        lines.append('    bundle exec rake assets:precompile')

    if pr_groups:
        lines.append('')
        lines.append('RUN dnf remove -y patchutils && dnf clean all && rm -f /tmp/*.diff')
    lines.append(f'USER {final_user}')
    if entrypoint:
        lines.append(f'ENTRYPOINT {json.dumps([str(arg) for arg in entrypoint])}')
    if cmd:
        lines.append(f'CMD {json.dumps([str(arg) for arg in cmd])}')
    lines.append('')

    return '\n'.join(lines)


def build_image(build_dir, tag, labels=None, authfile=None):
    """Run podman build and return success status."""
    cmd = ['podman', 'build', '-t', tag, '-f', 'Containerfile']
    for key, value in (labels or {}).items():
        cmd += ['--label', f'{key}={value}']
    if authfile:
        cmd += ['--authfile', authfile]
    cmd.append('.')
    log.info('Building: %s', ' '.join(cmd))
    result = subprocess.run(cmd, cwd=build_dir)
    return result.returncode == 0


def ensure_base_image(base, authfile=None, pull=True):
    """Make sure the base image is in local storage; pull it if allowed."""
    if subprocess.run(['podman', 'image', 'exists', base]).returncode == 0:
        return True
    if not pull:
        return False
    cmd = ['podman', 'pull', '-q']
    if authfile:
        cmd += ['--authfile', authfile]
    cmd.append(base)
    log.info('Pulling base image %s', base)
    return subprocess.run(cmd, capture_output=True, text=True).returncode == 0


def image_user(image):
    """Return the image's configured USER (empty string means root)."""
    result = subprocess.run(
        ['podman', 'image', 'inspect', '--format', '{{.Config.User}}', image],
        capture_output=True, text=True,
    )
    if result.returncode != 0:
        return None
    return result.stdout.strip() or 'root'


def installed_nvras(image, names):
    """Return {name: nvra} for the given package names installed in image."""
    result = subprocess.run(
        ['podman', 'run', '--rm', '--entrypoint', 'rpm', image,
         '-q', '--qf', '%{NAME} %{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}\\n', *names],
        capture_output=True, text=True,
    )
    found = {}
    for line in result.stdout.splitlines():
        parts = line.split()
        if len(parts) == 2:
            found[parts[0]] = parts[1]
    return found


def nvra_name(nvra):
    """'tomcat-lib-10.1.49-6.el10.noarch' -> 'tomcat-lib'."""
    return nvra.rsplit('.', 1)[0].rsplit('-', 2)[0]


def report_rpms(base, tag, nvras):
    """Log requested vs installed RPMs; warn when an entry did not take effect."""
    if not nvras:
        return
    names = [nvra_name(n) for n in nvras]
    before = installed_nvras(base, names)
    after = installed_nvras(tag, names)
    for nvra, name in zip(nvras, names):
        got = after.get(name, 'not installed')
        if before.get(name) == nvra:
            log.warning('%s: base image already provides %s; the entry is obsolete', name, nvra)
        elif got != nvra:
            log.warning('%s: requested %s but image has %s', name, nvra, got)
        else:
            log.info('%s: %s -> %s', name, before.get(name, 'not installed'), got)


def collect_pr_entries(build_dir, apply_prs=None, prs=(), diffs=(), excludes=None):
    """Fetch/copy diffs into build_dir; return pr_groups for generate_containerfile."""
    pr_entries = []
    if apply_prs:
        for target in apply_prs['targets']:
            org = target['org']
            repo = target['repo']
            base_dir = target['base_dir']
            forge = target.get('forge', DEFAULT_FORGE)
            target_excludes = target.get('exclude_patterns', DEFAULT_EXCLUDES)
            for pr_number in target['prs']:
                diff_file = fetch_diff(org, repo, int(pr_number), build_dir, forge)
                pr_entries.append((org, repo, int(pr_number), diff_file, base_dir, target_excludes))
        return pr_entries

    excludes = excludes or DEFAULT_EXCLUDES
    for org, repo, pr_number in prs:
        diff_file = fetch_diff(org, repo, pr_number, build_dir)
        base_dir = '/usr/share/foreman' if repo == 'foreman' else f'/usr/share/gems/gems/{repo}-*'
        pr_entries.append((org, repo, pr_number, diff_file, base_dir, excludes))
    for org, repo, diff_path in diffs:
        diff_file = copy_diff(org, repo, diff_path, build_dir)
        base_dir = '/usr/share/foreman' if repo == 'foreman' else f'/usr/share/gems/gems/{repo}-*'
        pr_entries.append((org, repo, os.path.basename(diff_path), diff_file, base_dir, excludes))
    return pr_entries


def gem_changes(pr_entries, build_dir):
    """Derive gem installs/removals and gemspec patches from the PR diffs."""
    auto_gems = []
    auto_removes = set()
    spec_patches = []  # (base_dir, gem_name, old_version, new_version)
    spec_removes = []  # (base_dir, gem_name)
    for _, _, _, diff_file, base_dir, _ in pr_entries:
        gems_install, gems_remove, old_versions = parse_gemspec_changes(os.path.join(build_dir, diff_file))
        if gems_install or gems_remove:
            log.info('Gemspec changes detected in %s: install=%s remove=%s',
                     diff_file, gems_install, gems_remove)
        auto_gems.extend(gems_install)
        auto_removes.update(gems_remove)
        for gem_spec in gems_install:
            gem_name = gem_spec.split(':')[0]
            new_version = gem_spec.split(':', 1)[1] if ':' in gem_spec else None
            old_version = old_versions.get(gem_name)
            if old_version or new_version:
                spec_patches.append((base_dir, gem_name, old_version, new_version))
        for gem_name in gems_remove:
            spec_removes.append((base_dir, gem_name))
    return auto_gems, sorted(auto_removes), spec_patches, spec_removes


def build_patched_image(base, tag, rpms=(), apply_prs=None, prs=(), diffs=(), excludes=None,
                        rebuild_assets=False, labels=None, authfile=None,
                        dry_run=False, keep_builddir=False, entrypoint=None, cmd=None):
    """Build tag from base with the given RPMs and patches. Returns True on success."""
    if not ensure_base_image(base, authfile, pull=not dry_run) and not dry_run:
        log.error('Cannot pull base image %s', base)
        return False
    final_user = image_user(base)
    if final_user is None:
        if not dry_run:
            log.error('Cannot inspect base image %s', base)
            return False
        log.warning('Base image %s not in local storage; assuming USER root for the dry run', base)
        final_user = 'root'

    build_dir = tempfile.mkdtemp(prefix='patched-image-')
    log.info('Build directory: %s', build_dir)
    try:
        pr_entries = collect_pr_entries(build_dir, apply_prs, prs, diffs, excludes)
        gems, removes, spec_patches, spec_removes = gem_changes(pr_entries, build_dir)
        rpm_args, nvras = stage_rpms(rpms, build_dir, download=not dry_run)

        containerfile = generate_containerfile(
            pr_entries, base, gems, removes, spec_patches, spec_removes, rebuild_assets,
            rpm_args=rpm_args, has_local_rpms=os.path.isdir(os.path.join(build_dir, 'rpms')),
            final_user=final_user, entrypoint=entrypoint, cmd=cmd,
        )
        cf_path = os.path.join(build_dir, 'Containerfile')
        with open(cf_path, 'w') as f:
            f.write(containerfile)

        if dry_run:
            print(containerfile)
            log.info('Dry run — Containerfile written to %s', cf_path)
            return True

        if not build_image(build_dir, tag, labels, authfile):
            log.error('Build failed')
            return False
        report_rpms(base, tag, nvras)
        return True
    finally:
        if keep_builddir:
            log.info('Build directory kept: %s', build_dir)
        else:
            shutil.rmtree(build_dir, ignore_errors=True)


def main():
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument(
        '--base', '--base-image', dest='base', default='quay.io/foreman/foreman:nightly',
        help='Base container image (default: %(default)s)',
    )
    parser.add_argument(
        '--apply-prs', metavar='JSON',
        help='apply_prs JSON/YAML string (same format as the Ansible role)',
    )
    parser.add_argument(
        '--pr', action='append', type=parse_pr,
        metavar='ORG/REPO:NUMBER',
        help='PR to apply (repeatable). Accepts org/repo:number or GitHub PR URL.',
    )
    parser.add_argument(
        '--diff', action='append', type=parse_diff,
        metavar='ORG/REPO:/PATH/TO.diff',
        help='Local diff to apply (repeatable). E.g. theforeman/foreman:/tmp/foreman.diff',
    )
    parser.add_argument(
        '--rpm', action='append', metavar='URL|NVR|PATH',
        help='RPM to install (repeatable); all are installed in one dnf transaction',
    )
    parser.add_argument(
        '--label', action='append', metavar='KEY=VALUE',
        help='Label to set on the built image (repeatable)',
    )
    parser.add_argument(
        '--authfile', metavar='PATH',
        help='Registry auth file for pulling the base image',
    )

    parser.add_argument(
        '--tag', default='localhost/foreman:patched',
        help='Output image tag (default: %(default)s)',
    )
    parser.add_argument(
        '--exclude', action='append', metavar='PATTERN',
        help=f'filterdiff exclude pattern (default: {DEFAULT_EXCLUDES})',
    )
    parser.add_argument(
        '--rebuild-assets', action='store_true',
        help='Run rake assets:precompile after patching (for JS/webpack PRs)',
    )
    parser.add_argument(
        '--keep-builddir', action='store_true',
        help='Keep temporary build directory for debugging',
    )
    parser.add_argument(
        '--dry-run', action='store_true',
        help='Generate Containerfile and print it, but do not build',
    )
    parser.add_argument(
        '-v', '--verbose', action='store_true',
        help='Enable debug logging',
    )
    args = parser.parse_args()

    if not (args.apply_prs or args.pr or args.diff or args.rpm):
        parser.error('one of --apply-prs, --pr, --diff or --rpm is required')
    labels = {}
    for item in args.label or []:
        key, sep, value = item.partition('=')
        if not sep:
            parser.error(f'Invalid --label {item!r}, expected KEY=VALUE')
        labels[key] = value

    logging.basicConfig(
        level=logging.DEBUG if args.verbose else logging.INFO,
        format='%(levelname)s: %(message)s',
        stream=sys.stderr,
    )

    ok = build_patched_image(
        args.base, args.tag,
        rpms=args.rpm or [],
        apply_prs=parse_apply_prs(args.apply_prs) if args.apply_prs else None,
        prs=args.pr or [], diffs=args.diff or [], excludes=args.exclude,
        rebuild_assets=args.rebuild_assets, labels=labels, authfile=args.authfile,
        dry_run=args.dry_run, keep_builddir=args.keep_builddir,
    )
    if not ok:
        sys.exit(1)
    if not args.dry_run:
        print(f'\nImage built: {args.tag}')
        print('Point the service at it with an /etc/containers/systemd/<service>.image.d/ drop-in:')
        print(f'  [Image]\n  Image={args.tag}\n  Policy=never')


if __name__ == '__main__':
    main()
